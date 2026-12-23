#!/bin/sh
# Install for the current user on the always-on machine that takes the backups.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
install -D -m 0755 "$here/dragonleap-backup" "$HOME/.local/bin/dragonleap-backup"
install -D -m 0644 -t "$HOME/.config/systemd/user" "$here/dragonleap-backup.service" "$here/dragonleap-backup.timer"
[ -e "$HOME/.config/dragonleap/backup.env" ] || install -D -m 0600 "$here/backup.env.example" "$HOME/.config/dragonleap/backup.env"
systemctl --user daemon-reload
systemctl --user enable --now dragonleap-backup.timer
echo "Edit ~/.config/dragonleap/backup.env, list public keys in ~/.config/dragonleap/backup.recipients, then: dragonleap-backup run"
