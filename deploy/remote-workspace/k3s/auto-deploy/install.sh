#!/usr/bin/env bash
set -euo pipefail
if [ "$(id -u)" -ne 0 ]; then
  echo "Run as root on t5810-u01." >&2
  exit 1
fi
DIR="$(CDPATH='' cd "$(dirname "$0")" && pwd -P)"
install -o root -g root -m 0755 "$DIR/../kolmogor-accounts-deploy" /usr/local/sbin/kolmogor-accounts-deploy
install -o root -g root -m 0755 "$DIR/kolmogor-u01-auto-deploy.py" /usr/local/sbin/kolmogor-u01-auto-deploy.py
install -o root -g root -m 0644 "$DIR/kolmogor-u01-auto-deploy.service" /etc/systemd/system/kolmogor-u01-auto-deploy.service
install -o root -g root -m 0644 "$DIR/kolmogor-u01-auto-deploy.timer" /etc/systemd/system/kolmogor-u01-auto-deploy.timer
install -d -o root -g root -m 0700 /var/lib/kolmogor-auto-deploy
systemctl daemon-reload
systemctl enable --now kolmogor-u01-auto-deploy.timer
systemctl start kolmogor-u01-auto-deploy.service
echo "Installed kolmogor-accounts-deploy and kolmogor-u01-auto-deploy.timer."
