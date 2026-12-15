#!/usr/bin/env bash
# Run on the build host as root, from the unpacked checkout, after /etc/vibeci
# holds vibeci.env, github-app.pem and forks/*.env. Idempotent: rerun after
# updating the code or the Freehand source in build/freehand.
set -euo pipefail
src="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for tool in podman openssl jq git curl rsync; do
    command -v "$tool" >/dev/null || dnf install -y "$tool" 2>/dev/null || apt-get install -y "$tool"
done
for f in vibeci.env github-app.pem; do
    [ -s "/etc/vibeci/$f" ] || { echo "missing /etc/vibeci/$f" >&2; exit 1; }
done
chmod 700 /etc/vibeci; chmod 600 /etc/vibeci/github-app.pem
ls /etc/vibeci/forks/*.env >/dev/null || { echo "no /etc/vibeci/forks/*.env" >&2; exit 1; }

if [ "$src" != /opt/vibeci ]; then
    mkdir -p /opt/vibeci
    rsync -a --delete --exclude build "$src/" /opt/vibeci/
    [ -d "$src/build/freehand" ] && rsync -a --delete "$src/build/freehand/" /opt/vibeci/build/freehand/
fi
podman network exists vibeci || podman network create vibeci
/opt/vibeci/vibeci build
install -m 644 /opt/vibeci/deploy/vibeci.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable vibeci.service
systemctl restart vibeci.service
systemctl --no-pager --lines=5 status vibeci.service
