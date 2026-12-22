#!/bin/sh
# Install dragond on macOS as a root LaunchDaemon in TUN mode (a utun device, routes, MagicDNS).
# Needs root. From this directory:
#   sudo ./install-daemon.sh --bin /path/to/dragond --engine-dir /path/to/engine [--user NAME]
# If the per-user launch agent from install.sh is present, its device state moves here, so the Mac keeps its
# identity and tailnet address; the old agent is stopped and disabled. ./uninstall-daemon.sh puts it back.
# Idempotent: never overwrites an existing /etc/dragonleap/dragond.toml or the device's state.
set -eu
[ "$(id -u)" = 0 ] || { echo "run this with sudo" >&2; exit 2; }
bin=; eng=; user=${SUDO_USER:-}
while [ $# -gt 0 ]; do
    case $1 in --bin) bin=$2; shift 2 ;; --engine-dir) eng=$2; shift 2 ;; --user) user=$2; shift 2 ;; *) echo "unknown option $1" >&2; exit 2 ;; esac
done
[ -x "$bin" ] && [ -x "$eng/dragond-engine" ] && [ -x "$eng/dragond-engine-cli" ] || { echo "usage: sudo install-daemon.sh --bin DRAGOND --engine-dir DIR [--user NAME]" >&2; exit 2; }
cd "$(dirname "$0")"
label=com.dragonleap.dragond.daemon
lib=/usr/local/lib/dragonleap; state=/var/lib/dragonleap/dragond
mkdir -p "$lib" /etc/dragonleap "$state" /var/run/dragonleap
chmod 755 "$lib"; chmod 700 /var/lib/dragonleap "$state"
# root owns the binaries it runs: never run root code from a folder a user can write to.
install -o root -g wheel -m755 "$bin" "$lib/dragond"
install -o root -g wheel -m755 "$eng/dragond-engine" "$lib/dragond-engine"
install -o root -g wheel -m755 "$eng/dragond-engine-cli" "$lib/dragond-engine-cli"
[ -f /etc/dragonleap/dragond.toml ] || { install -o root -g wheel -m600 dragond-system.toml.example /etc/dragonleap/dragond.toml; }
/usr/local/lib/dragonleap/dragond config --config /etc/dragonleap/dragond.toml >/dev/null

# Move the per-user agent's identity here, then stop the agent (both cannot own UDP 41642 and the node key).
if [ -n "$user" ]; then
    uid=$(id -u "$user"); home=$(dscl . -read "/Users/$user" NFSHomeDirectory | awk '{print $2}')
    old="$home/Library/Application Support/DragonLeap/tailnet/state"
    agent="$home/Library/LaunchAgents/com.dragonleap.dragond.plist"
    launchctl bootout "gui/$uid/com.dragonleap.dragond" 2>/dev/null || true
    if [ -d "$old/engine" ] && [ ! -e "$state/engine/tailscaled.state" ]; then
        cp -Rp "$old/." "$state/"; chown -R root:wheel "$state"; chmod -R go-rwx "$state"
        echo "Moved the device identity from the per-user agent."
    fi
    [ -f "$agent" ] && mv "$agent" "$agent.disabled-by-daemon" || true
fi

install -o root -g wheel -m644 com.dragonleap.dragond.daemon.plist.example "/Library/LaunchDaemons/$label.plist"
launchctl bootout "system/$label" 2>/dev/null || true
# bootstrap right after bootout fails with "Input/output error" until launchd has finished unloading it
n=0; while launchctl print "system/$label" >/dev/null 2>&1 && [ $n -lt 20 ]; do sleep 1; n=$((n+1)); done
launchctl enable "system/$label" 2>/dev/null || true
n=0; until launchctl bootstrap system "/Library/LaunchDaemons/$label.plist" 2>/dev/null; do
    n=$((n+1)); [ $n -ge 10 ] && { echo "launchctl bootstrap failed after 10 tries" >&2; exit 1; }; sleep 2
done
launchctl kickstart -k "system/$label" >/dev/null 2>&1 || true
echo "Installed and started (log: /var/log/dragonleap-dragond.log). Socket: /var/run/dragonleap/dragond.sock (group admin)."
echo "Check:  dragonctl status     (mode is tun when no Tailscale is running)"
