#!/bin/sh
# Install for the current user. Write ~/.config/dragonleap/check.toml first (see check.example.toml).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
[ -e "$HOME/.config/dragonleap/check.toml" ] || { echo "write ~/.config/dragonleap/check.toml first" >&2; exit 1; }
install -D -m 0755 "$here/dragonleap-check" "$HOME/.local/bin/dragonleap-check"
install -D -m 0644 -t "$HOME/.config/systemd/user" "$here/dragonleap-check.service" "$here/dragonleap-check.timer"
systemctl --user daemon-reload
systemctl --user enable --now dragonleap-check.timer
