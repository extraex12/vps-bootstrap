#!/usr/bin/env bash
# One-time setup for the vps-bots pull deployer. Safe to re-run (it also upgrades the deployer).
# Run as root:  bash vps-setup.sh
set -euo pipefail
GITHUB_ED25519="github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

[[ $(id -u) -eq 0 ]] || { echo "Please run as root (sudo bash $0)"; exit 1; }
command -v systemctl >/dev/null || { echo "systemd is required"; exit 1; }

echo "==> Installing packages"
if command -v apt-get >/dev/null; then
  DEBIAN_FRONTEND=noninteractive apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git python3 python3-venv python3-pip rsync curl openssh-client util-linux >/dev/null
elif command -v dnf >/dev/null; then
  dnf install -y -q git python3 python3-pip rsync curl openssh-clients util-linux
else
  echo "Unsupported distro: install git python3 python3-venv rsync curl manually, then re-run"; exit 1
fi

echo "==> Creating folders"
install -d -m 700 /etc/vps-deployer
install -d -m 700 /etc/vps-bots
install -d -m 755 /var/lib/vps-deployer /opt/vb

echo "==> Deploy key"
if [[ ! -f /etc/vps-deployer/deploy_key ]]; then
  ssh-keygen -q -t ed25519 -N "" -C "vps-deployer@$(hostname -s)" -f /etc/vps-deployer/deploy_key
fi
chmod 600 /etc/vps-deployer/deploy_key
echo "$GITHUB_ED25519" >/etc/vps-deployer/known_hosts

echo "==> Telegram alerts"
if [[ ! -f /etc/vps-deployer/deployer.env ]]; then
  echo "Paste the Telegram bot token for deployer and bot alerts (create one with @BotFather), or press Enter to skip:"
  read -r TG_TOKEN || TG_TOKEN=""
  TG_CHAT=""
  if [[ -n $TG_TOKEN ]]; then
    echo "Paste your Telegram chat ID:"
    read -r TG_CHAT || TG_CHAT=""
  fi
  umask 077
  printf 'TELEGRAM_BOT_TOKEN=%s\nTELEGRAM_CHAT_ID=%s\n' "$TG_TOKEN" "$TG_CHAT" >/etc/vps-deployer/deployer.env
  [[ -f /etc/vps-bots/shared.env ]] || cp /etc/vps-deployer/deployer.env /etc/vps-bots/shared.env
  umask 022
else
  echo "   keeping existing /etc/vps-deployer/deployer.env"
fi
chmod 600 /etc/vps-deployer/deployer.env /etc/vps-bots/shared.env 2>/dev/null || true

echo "==> Installing deployer"
cat >/usr/local/sbin/vps-deployer <<'__VPS_DEPLOYER__'
#!/usr/bin/env bash
# vps-deployer: pulls the private vps-bots repo and installs each bot in bots/<name>/
# Bots must be MODE=paper (no orders) or MODE=demo (orders on Binance Demo only). Live trading is refused.
# as a sandboxed systemd unit running under its own user.
#
# Installed to /usr/local/sbin/vps-deployer by setup.sh and run as root every
# 5 minutes by vps-deployer.timer. It never executes scripts from the repo as root:
# bot code runs only as the unprivileged user vb-<name>.
#
# Manual use:   vps-deployer            normal run
#               FORCE=1 vps-deployer    redeploy every bot
#               vps-deployer status     print the last status summary
set -uo pipefail

REPO_URL=${REPO_URL:-git@github.com:extraex12/vps-bots.git}
BRANCH=${BRANCH:-main}
CONF_DIR=${CONF_DIR:-/etc/vps-deployer}
SECRETS_DIR=${SECRETS_DIR:-/etc/vps-bots}
STATE_DIR=${STATE_DIR:-/var/lib/vps-deployer}
BOT_ROOT=${BOT_ROOT:-/opt/vb}
DATA_ROOT=${DATA_ROOT:-/var/lib}
UNIT_DIR=${UNIT_DIR:-/etc/systemd/system}
NOTIFY_CMD=${NOTIFY_CMD:-/usr/local/sbin/vps-notify}
FORCE=${FORCE:-0}
PREFIX=vb-
REPO_DIR=$STATE_DIR/repo
MARK_DIR=$STATE_DIR/deployed

if [[ ${1:-} == status ]]; then cat "$STATE_DIR/status.txt" 2>/dev/null || echo "no status yet"; exit 0; fi

export GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-"ssh -i $CONF_DIR/deploy_key -o IdentitiesOnly=yes -o UserKnownHostsFile=$CONF_DIR/known_hosts -o StrictHostKeyChecking=yes -o BatchMode=yes"}
umask 022
mkdir -p "$STATE_DIR" "$MARK_DIR" "$BOT_ROOT" "$SECRETS_DIR"
exec 9>"$STATE_DIR/lock"
flock -n 9 || exit 0

HOST=$(hostname -s 2>/dev/null || echo vps)
REPORT=()
log()  { echo "[vps-deployer] $*"; }
note() { log "$*"; REPORT+=("$*"); }
notify() { "$NOTIFY_CMD" "$1" >/dev/null 2>&1 || log "notify failed"; }
send_report() {
  ((${#REPORT[@]})) || return 0
  local head="🖥 $HOST deployer"
  [[ -n ${COMMIT:-} ]] && head+=" @ ${COMMIT:0:7} (${SUBJECT:-})"
  notify "$head"$'\n'"$(printf '• %s\n' "${REPORT[@]}")"
}

# ---------- 1. Sync the repo ----------
fetch_state=$STATE_DIR/fetch_failed
if [[ ! -d $REPO_DIR/.git ]]; then
  rm -rf "$REPO_DIR"
  if ! err=$(git clone -q --branch "$BRANCH" "$REPO_URL" "$REPO_DIR" 2>&1); then
    log "clone failed: $err"
    if [[ ! -e $fetch_state ]]; then
      touch "$fetch_state"
      notify "🖥 $HOST deployer: cannot reach the vps-bots repo yet (deploy key not added, or repo empty). I will keep retrying every 5 minutes."
    fi
    exit 1
  fi
else
  if ! err=$(git -C "$REPO_DIR" fetch -q origin "$BRANCH" 2>&1); then
    log "fetch failed: $err"
    if [[ ! -e $fetch_state ]]; then
      touch "$fetch_state"
      notify "🖥 $HOST deployer: git fetch failed; bots keep running on the last version. Error: ${err:0:300}"
    fi
    exit 1
  fi
fi
if [[ -e $fetch_state ]]; then rm -f "$fetch_state"; note "repo reachable again"; fi

old=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)
new=$(git -C "$REPO_DIR" rev-parse "origin/$BRANCH")
pending=$(grep -l ' pending$' "$MARK_DIR"/* 2>/dev/null | wc -l)
if [[ $old == "$new" && $FORCE != 1 && $pending -eq 0 && -e $STATE_DIR/status.txt ]]; then
  exit 0
fi
git -C "$REPO_DIR" reset -q --hard "origin/$BRANCH"
git -C "$REPO_DIR" clean -qfdx
COMMIT=$new
SUBJECT=$(git -C "$REPO_DIR" log -1 --format=%s | cut -c1-80)

# ---------- 2. Helpers ----------
declare -A C
parse_conf() {
  C=()
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ $line =~ ^([A-Z_]+)=(.*)$ ]] || { ERR="bad line: $line"; return 1; }
    local k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
    v=${v#\"}; v=${v%\"}
    C[$k]=$v
  done <"$1"
}

validate() { # dir name -> echoes error, returns 1 on failure
  local dir=$1 name=$2
  [[ $name =~ ^[a-z0-9][a-z0-9-]{0,22}$ ]] || { ERR="folder name must be lowercase letters, digits, dashes (max 23)"; return 1; }
  [[ ${C[NAME]:-} == "$name" ]] || { ERR="NAME must equal the folder name"; return 1; }
  [[ ${C[MODE]:-} =~ ^(paper|demo)$ ]] || { ERR="MODE must be paper or demo (live trading is refused)"; return 1; }
  if [[ ${C[MODE]} == demo ]] && grep -rIlE '//(fapi|dapi)\.binance\.com' --include='*.py' "$dir" >/dev/null 2>&1; then
    ERR="MODE=demo bot references a live futures endpoint (fapi/dapi.binance.com); refused"; return 1
  fi
  C[TYPE]=${C[TYPE]:-timer}; C[ENABLED]=${C[ENABLED]:-yes}; C[RUN_ON_DEPLOY]=${C[RUN_ON_DEPLOY]:-no}
  C[TIMEOUT_MIN]=${C[TIMEOUT_MIN]:-15}; C[MEMORY_MAX]=${C[MEMORY_MAX]:-300M}; C[REQUIRES]=${C[REQUIRES]:-}
  [[ ${C[TYPE]} =~ ^(timer|service)$ ]] || { ERR="TYPE must be timer or service"; return 1; }
  [[ ${C[ENABLED]} =~ ^(yes|no)$ && ${C[RUN_ON_DEPLOY]} =~ ^(yes|no)$ ]] || { ERR="ENABLED/RUN_ON_DEPLOY must be yes or no"; return 1; }
  [[ ${C[TIMEOUT_MIN]} =~ ^[0-9]{1,4}$ ]] || { ERR="TIMEOUT_MIN must be minutes"; return 1; }
  [[ ${C[MEMORY_MAX]} =~ ^[0-9]{1,5}[KMG]$ ]] || { ERR="MEMORY_MAX like 300M"; return 1; }
  [[ ${C[REQUIRES]} =~ ^[A-Z0-9_,]*$ ]] || { ERR="REQUIRES must be comma-separated VAR names"; return 1; }
  local e=${C[ENTRY]:-}
  [[ $e =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*\.py$ && $e != *..* ]] || { ERR="ENTRY must be a relative .py path"; return 1; }
  [[ -f $dir/$e ]] || { ERR="ENTRY file $e not found"; return 1; }
  if [[ ${C[TYPE]} == timer ]]; then
    local s=${C[SCHEDULE]:-}
    [[ -n $s && $s =~ ^[A-Za-z0-9\ :*,./~-]+$ ]] || { ERR="SCHEDULE missing or has invalid characters"; return 1; }
    systemd-analyze calendar "$s" >/dev/null 2>&1 || { ERR="SCHEDULE '$s' is not a valid systemd OnCalendar value"; return 1; }
  fi
  local f out
  while IFS= read -r -d '' f; do
    out=$(python3 -c 'import ast,sys; ast.parse(open(sys.argv[1],encoding="utf-8").read(), sys.argv[1])' "$f" 2>&1) \
      || { ERR="syntax error in ${f#"$dir"/}: $(tail -1 <<<"$out")"; return 1; }
  done < <(find "$dir" -name '*.py' -print0)
  return 0
}

env_keys() { # print non-empty KEY names from env files
  local f
  for f in "$@"; do [[ -r $f ]] && grep -E '^[A-Za-z_][A-Za-z0-9_]*=.+' "$f" | cut -d= -f1; done | sort -u
}

write_if_changed() { # path content -> returns 0 if changed
  if [[ -f $1 ]] && [[ $(cat "$1") == "$2" ]]; then return 1; fi
  printf '%s\n' "$2" >"$1"; return 0
}

stop_bot() {
  local u=$PREFIX$1
  systemctl disable --now "$u.timer" >/dev/null 2>&1
  systemctl disable --now "$u.service" >/dev/null 2>&1
}

# ---------- 3. Deploy each bot ----------
declare -A SEEN
for conf in "$REPO_DIR"/bots/*/bot.conf; do
  [[ -f $conf ]] || continue
  dir=${conf%/bot.conf}; name=${dir##*/}; SEEN[$name]=1
  unit=$PREFIX$name; user=$PREFIX$name
  mark=$MARK_DIR/$name
  prev_hash=""; prev_state=""
  [[ -f $mark ]] && read -r prev_hash prev_state <"$mark"
  hash=$(git -C "$REPO_DIR" rev-parse "HEAD:bots/$name")

  ERR=""
  if ! parse_conf "$conf"; then
    [[ $hash != "$prev_hash" ]] && note "$name: NOT deployed, bot.conf $ERR (old version left running)"
    echo "$hash failed" >"$mark"; continue
  fi
  if ! validate "$dir" "$name"; then
    [[ $hash != "$prev_hash" || $FORCE == 1 ]] && note "$name: NOT deployed, $ERR (old version left running)"
    echo "$hash failed" >"$mark"; continue
  fi
  if [[ ${C[ENABLED]} == no ]]; then
    if [[ $prev_state != disabled ]]; then stop_bot "$name"; note "$name: disabled (stopped, data kept)"; fi
    echo "$hash disabled" >"$mark"; continue
  fi

  changed=0
  if [[ $hash != "$prev_hash" || $prev_state == failed || $FORCE == 1 ]]; then
    changed=1
    id -u "$user" >/dev/null 2>&1 || useradd --system --no-create-home --home-dir "$DATA_ROOT/$user" --shell /usr/sbin/nologin "$user"
    install -d -m 755 -o root -g root "$BOT_ROOT/$name" "$BOT_ROOT/$name/app"
    install -d -m 750 -o "$user" -g "$user" "$DATA_ROOT/$user"
    rsync -a --delete --exclude='.env' --exclude='*.env' --exclude='__pycache__' "$dir/" "$BOT_ROOT/$name/app/"
    chown -R root:root "$BOT_ROOT/$name/app"; chmod -R u=rwX,go=rX "$BOT_ROOT/$name/app"

    # Python venv owned by the bot user; reinstall only when requirements change.
    venv=$BOT_ROOT/$name/venv
    req=$BOT_ROOT/$name/app/requirements.txt
    reqhash=$( [[ -f $req ]] && sha256sum "$req" | cut -c1-16 || echo none )
    if [[ ! -x $venv/bin/python || $(cat "$BOT_ROOT/$name/.reqhash" 2>/dev/null) != "$reqhash" ]]; then
      rm -rf "$venv"; install -d -m 755 -o "$user" -g "$user" "$venv"
      if ! out=$(runuser -u "$user" -- python3 -m venv "$venv" 2>&1); then
        note "$name: NOT deployed, venv failed: $(tail -1 <<<"$out")"; echo "$hash failed" >"$mark"; continue
      fi
      if [[ -f $req ]] && ! out=$(runuser -u "$user" -- "$venv/bin/pip" install -q --no-cache-dir --disable-pip-version-check -r "$req" 2>&1); then
        note "$name: NOT deployed, pip install failed: $(tail -1 <<<"$out")"; echo "$hash failed" >"$mark"; continue
      fi
      echo "$reqhash" >"$BOT_ROOT/$name/.reqhash"
    fi

    # Secrets template (never overwrites an existing file).
    if [[ ! -e $SECRETS_DIR/$name.env && -f $dir/.env.example ]]; then
      install -m 600 -o root -g root "$dir/.env.example" "$SECRETS_DIR/$name.env"
    fi

    if [[ ${C[TYPE]} == timer ]]; then svc_type=oneshot; restart=""; timeout="TimeoutStartSec=${C[TIMEOUT_MIN]}min"
    else svc_type=simple; restart=$'Restart=on-failure\nRestartSec=30'; timeout=""; fi
    svc="[Unit]
Description=${C[MODE]} bot $name (managed by vps-deployer)
Wants=network-online.target
After=network-online.target
OnFailure=vb-failure@%n.service

[Service]
Type=$svc_type
User=$user
Group=$user
WorkingDirectory=$DATA_ROOT/$user
Environment=BOT_NAME=$name BOT_DATA_DIR=$DATA_ROOT/$user BOT_MODE=${C[MODE]} PYTHONUNBUFFERED=1
EnvironmentFile=-$SECRETS_DIR/shared.env
EnvironmentFile=-$SECRETS_DIR/$name.env
ExecStart=$venv/bin/python $BOT_ROOT/$name/app/${C[ENTRY]}
$restart
$timeout
MemoryMax=${C[MEMORY_MAX]}
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=$DATA_ROOT/$user
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes

[Install]
WantedBy=multi-user.target"
    write_if_changed "$UNIT_DIR/$unit.service" "$svc"
    if [[ ${C[TYPE]} == timer ]]; then
      write_if_changed "$UNIT_DIR/$unit.timer" "[Unit]
Description=Schedule for ${C[MODE]} bot $name

[Timer]
OnCalendar=${C[SCHEDULE]}
Persistent=true
AccuracySec=1s

[Install]
WantedBy=timers.target"
    else
      rm -f "$UNIT_DIR/$unit.timer"
    fi
    systemctl daemon-reload
  fi

  # Secrets check: every REQUIRES key must be non-empty in shared.env or <name>.env.
  missing=()
  if [[ -n ${C[REQUIRES]} ]]; then
    have=$(env_keys "$SECRETS_DIR/shared.env" "$SECRETS_DIR/$name.env")
    IFS=, read -ra reqs <<<"${C[REQUIRES]}"
    for k in "${reqs[@]}"; do [[ -n $k ]] && ! grep -qx "$k" <<<"$have" && missing+=("$k"); done
  fi
  if ((${#missing[@]})); then
    stop_bot "$name"
    if ((changed)) || [[ $prev_state != pending ]]; then
      note "$name: installed but WAITING for secrets ${missing[*]} in $SECRETS_DIR/$name.env"
    fi
    echo "$hash pending" >"$mark"; continue
  fi

  if ((changed)) || [[ $prev_state != active ]]; then
    if [[ ${C[TYPE]} == timer ]]; then
      systemctl enable "$unit.timer" >/dev/null 2>&1; systemctl restart "$unit.timer"
      extra=""
      if [[ ${C[RUN_ON_DEPLOY]} == yes ]]; then systemctl start --no-block "$unit.service"; extra=", test run started"; fi
      nxt=$(systemctl show "$unit.timer" -p NextElapseUSecRealtime --value 2>/dev/null)
      note "$name: deployed (timer '${C[SCHEDULE]}'${nxt:+, next run $nxt}$extra)"
    else
      systemctl enable "$unit.service" >/dev/null 2>&1; systemctl restart "$unit.service"
      note "$name: deployed (long-running service, restarted)"
    fi
  fi
  echo "$hash active" >"$mark"
done

# ---------- 4. Bots removed from the repo ----------
for mark in "$MARK_DIR"/*; do
  [[ -f $mark ]] || continue
  name=${mark##*/}
  [[ -n ${SEEN[$name]:-} ]] && continue
  stop_bot "$name"
  rm -f "$UNIT_DIR/$PREFIX$name.service" "$UNIT_DIR/$PREFIX$name.timer" "$mark"
  systemctl daemon-reload
  note "$name: removed from repo, stopped (user, data and secrets kept)"
done

# ---------- 5. Status ----------
{
  echo "vps-deployer status  $(date -u '+%F %T UTC')  commit ${COMMIT:0:7}  ${SUBJECT}"
  for mark in "$MARK_DIR"/*; do [[ -f $mark ]] && printf '  %-24s %s\n' "${mark##*/}" "$(cut -d' ' -f2 "$mark")"; done
} >"$STATE_DIR/status.txt"
send_report
exit 0
__VPS_DEPLOYER__
cat >/usr/local/sbin/vps-notify <<'__VPS_NOTIFY__'
#!/usr/bin/env bash
# vps-notify "message"  ->  sends a Telegram message using /etc/vps-deployer/deployer.env
set -u
ENV_FILE=${ENV_FILE:-/etc/vps-deployer/deployer.env}
TELEGRAM_BOT_TOKEN=""; TELEGRAM_CHAT_ID=""
if [[ -r $ENV_FILE ]]; then
  TELEGRAM_BOT_TOKEN=$(grep -E '^TELEGRAM_BOT_TOKEN=' "$ENV_FILE" | tail -1 | cut -d= -f2- | tr -d '"')
  TELEGRAM_CHAT_ID=$(grep -E '^TELEGRAM_CHAT_ID=' "$ENV_FILE" | tail -1 | cut -d= -f2- | tr -d '"')
fi
msg=${1:-"(empty)"}
msg=${msg:0:3900}
echo "$msg"
[[ -n $TELEGRAM_BOT_TOKEN && -n $TELEGRAM_CHAT_ID ]] || exit 0
# Token passed via curl config on stdin so it never appears in the process list.
curl -sS -m 20 -o /dev/null -K - \
  --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
  --data-urlencode "text=$msg" \
  --data-urlencode "disable_web_page_preview=true" <<EOF
url = "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage"
EOF
__VPS_NOTIFY__
cat >/usr/local/sbin/vps-notify-failure <<'__VPS_NOTIFY_FAILURE__'
#!/usr/bin/env bash
# Called by vb-failure@<unit>.service when a bot unit fails. Sends the last log lines to Telegram.
set -u
unit=${1:?unit}
logs=$(journalctl -u "$unit" -n 15 --no-pager -o cat 2>/dev/null | tail -c 3000)
/usr/local/sbin/vps-notify "❌ $(hostname -s) $unit FAILED
$logs"
__VPS_NOTIFY_FAILURE__
chmod 755 /usr/local/sbin/vps-deployer /usr/local/sbin/vps-notify /usr/local/sbin/vps-notify-failure

cat >/etc/systemd/system/vps-deployer.service <<'EOF'
[Unit]
Description=Pull vps-bots repo and deploy paper/demo bots
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-deployer
TimeoutStartSec=15min
EOF
cat >/etc/systemd/system/vps-deployer.timer <<'EOF'
[Unit]
Description=Run vps-deployer every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF
cat >/etc/systemd/system/vb-failure@.service <<'EOF'
[Unit]
Description=Telegram alert for failed unit %i

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-notify-failure %i
EOF
systemctl daemon-reload
systemctl enable --now vps-deployer.timer >/dev/null

/usr/local/sbin/vps-notify "🖥 $(hostname -s): vps-deployer installed. Waiting for the GitHub deploy key." >/dev/null || true

echo
echo "================================================================"
echo " Setup complete. Send this ONE line to Claude (it is a PUBLIC key,"
echo " safe to share; it only allows read access to the vps-bots repo):"
echo
cat /etc/vps-deployer/deploy_key.pub
echo "================================================================"
