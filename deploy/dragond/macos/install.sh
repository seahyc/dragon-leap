#!/bin/sh
# Install dragond on macOS as a per-user launch agent (no sudo; userspace mode only, see install-daemon.sh for TUN). Run from this directory:
#   ./install.sh --bin /path/to/dragond --engine-dir /path/to/engine
# --engine-dir holds dragond-engine and dragond-engine-cli (see tailnet/scripts/build-engine-darwin.sh).
# Idempotent: never overwrites an existing dragond.toml or the device's state.
set -eu
bin=; eng=
while [ $# -gt 0 ]; do
    case $1 in --bin) bin=$2; shift 2 ;; --engine-dir) eng=$2; shift 2 ;; *) echo "unknown option $1" >&2; exit 2 ;; esac
done
[ -x "$bin" ] && [ -x "$eng/dragond-engine" ] && [ -x "$eng/dragond-engine-cli" ] || { echo "usage: install.sh --bin DRAGOND --engine-dir DIR" >&2; exit 2; }
cd "$(dirname "$0")"
support="$HOME/Library/Application Support/DragonLeap/tailnet"   # a subfolder: the app owns its parent
logs="$HOME/Library/Logs/DragonLeap"
agent="$HOME/Library/LaunchAgents/com.dragonleap.dragond.plist"
mkdir -p "$support/bin" "$support/lib" "$support/run" "$logs" "$HOME/Library/LaunchAgents"
chmod 700 "$support/run"
install -m755 "$bin" "$support/bin/dragond"
install -m755 "$eng/dragond-engine" "$support/lib/dragond-engine"
install -m755 "$eng/dragond-engine-cli" "$support/lib/dragond-engine-cli"
render() { sed -e "s|@SUPPORT@|$support|g" -e "s|@LOGS@|$logs|g" "$1"; }
[ -f "$support/dragond.toml" ] || { render dragond.toml.example > "$support/dragond.toml"; chmod 600 "$support/dragond.toml"; }
render com.dragonleap.dragond.plist.example > "$agent"
uid=$(id -u)
launchctl bootout "gui/$uid/com.dragonleap.dragond" 2>/dev/null || true
launchctl bootstrap "gui/$uid" "$agent"
launchctl kickstart -k "gui/$uid/com.dragonleap.dragond" >/dev/null 2>&1 || true
echo "Installed and started (log: $logs/dragond.log)."
echo "Point dragonctl at it:  export DRAGOND_SOCKET='$support/run/dragond.sock'"
echo "Then:  dragonctl up --server https://PLANE --key-stdin --hostname NAME   (key from \`dragonctl pair\`)"
