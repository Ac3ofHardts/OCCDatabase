#!/usr/bin/env bash
# Install (or update) pull-based automatic deploys on this server:
#
#   sudo ./scripts/install-autodeploy.sh            # from deploy/, every 5 minutes
#   sudo ./scripts/install-autodeploy.sh 15min      # different interval
#
# Copies deploy/autodeploy/occ-autodeploy to /usr/local/sbin (root-owned, so a
# commit on main can't change it), writes /etc/occ-autodeploy.conf and a
# systemd service + timer that run it as the account that owns deploy/.env.
# Re-run after pulling a change to deploy/autodeploy/ to update the installed copy.
# Remove:  sudo systemctl disable --now occ-autodeploy.timer
set -euo pipefail
cd "$(dirname "$0")/.."

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
INTERVAL=${1:-5min}
[[ "$INTERVAL" =~ ^[0-9]+(s|min|h)$ ]] || { echo "interval like 5min, 30min, 1h" >&2; exit 1; }
[[ -f .env ]] || { echo "no deploy/.env here; run this in the live install" >&2; exit 1; }
for c in git curl python3 docker; do command -v "$c" >/dev/null || { echo "$c is required" >&2; exit 1; }; done

DEPLOY_DIR=$(cd .. && pwd -P)
RUN_AS=$(stat -c %U .env)
[[ "$RUN_AS" != root ]] || { echo "deploy/.env is owned by root; it should belong to the account that runs the stack" >&2; exit 1; }
id -nG "$RUN_AS" | tr ' ' '\n' | grep -qx docker || { echo "$RUN_AS isn't in the docker group" >&2; exit 1; }
REPO=$(git -C "$DEPLOY_DIR" remote get-url origin | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "origin isn't a GitHub repo: $REPO" >&2; exit 1; }

install -o root -g root -m 0755 autodeploy/occ-autodeploy /usr/local/sbin/occ-autodeploy

cat > /etc/occ-autodeploy.conf <<CONF
# Read by /usr/local/sbin/occ-autodeploy. Root-owned on purpose.
DEPLOY_DIR=$DEPLOY_DIR
REPO=$REPO
CI_WORKFLOW=ci.yml
CONF
chmod 0644 /etc/occ-autodeploy.conf

cat > /etc/systemd/system/occ-autodeploy.service <<UNIT
[Unit]
Description=Deploy the latest CI-passing commit of $REPO
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
User=$RUN_AS
ExecStart=/usr/local/sbin/occ-autodeploy
StateDirectory=occ-autodeploy
TimeoutStartSec=45min
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
UNIT

cat > /etc/systemd/system/occ-autodeploy.timer <<UNIT
[Unit]
Description=Check for a new deploy of $REPO every $INTERVAL

[Timer]
OnBootSec=2min
OnUnitInactiveSec=$INTERVAL
RandomizedDelaySec=30s

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable --now occ-autodeploy.timer
echo "Installed. Deploys $REPO main -> $DEPLOY_DIR as $RUN_AS, checking every $INTERVAL."
echo "Watch:  journalctl -u occ-autodeploy -f      Run now:  sudo systemctl start occ-autodeploy"
