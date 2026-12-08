# vps-bootstrap

Public one-time installer for the pull-based paper-bot deployer used by Paulo's VPS.
It contains no strategies and no secrets; the bot code lives in a private repo.

Run on the VPS as root:

```
curl -fsSL https://raw.githubusercontent.com/extraex12/vps-bootstrap/<commit>/vps-setup.sh -o /tmp/vps-setup.sh
sha256sum /tmp/vps-setup.sh     # compare with the hash Claude gives you
bash /tmp/vps-setup.sh
```
