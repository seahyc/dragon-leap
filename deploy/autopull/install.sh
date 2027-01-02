#!/bin/sh
# Keep a Linux host's checkout (and so the dragonctl that links into it) on main: a systemd user
# timer that fast-forwards it every 10 minutes. It never touches a checkout on another branch or with
# local commits, and does not rebuild dragond or copies under /opt (deploy/dragond/install.sh does).
set -eu
repo=$(cd "$(dirname "$0")/../.." && pwd)
units=$HOME/.config/systemd/user
mkdir -p "$units"
cat > "$units/dragonleap-pull.service" <<UNIT
[Unit]
Description=Fast-forward the DragonLeap checkout

[Service]
Type=oneshot
WorkingDirectory=$repo
ExecStart=/bin/sh -c 'test "\$(git branch --show-current)" = main && exec git pull -q --ff-only'
UNIT
cat > "$units/dragonleap-pull.timer" <<UNIT
[Unit]
Description=Fast-forward the DragonLeap checkout every 10 minutes

[Timer]
OnStartupSec=2min
OnUnitActiveSec=10min

[Install]
WantedBy=timers.target
UNIT
systemctl --user daemon-reload
systemctl --user enable --now dragonleap-pull.timer
