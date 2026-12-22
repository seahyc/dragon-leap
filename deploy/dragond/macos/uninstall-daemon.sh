#!/bin/sh
# Remove the macOS TUN daemon and go back to the per-user userspace agent (if install.sh set one up).
# Needs root. Keeps /var/lib/dragonleap/dragond (the device identity) unless --purge is given.
set -eu
[ "$(id -u)" = 0 ] || { echo "run this with sudo" >&2; exit 2; }
purge=0; user=${SUDO_USER:-}
while [ $# -gt 0 ]; do case $1 in --purge) purge=1; shift ;; --user) user=$2; shift 2 ;; *) echo "unknown option $1" >&2; exit 2 ;; esac; done
label=com.dragonleap.dragond.daemon
launchctl bootout "system/$label" 2>/dev/null || true
rm -f "/Library/LaunchDaemons/$label.plist"
rm -f /etc/resolver/dragon.internal   # the daemon removes its resolver files on a clean stop; this is the safety net
if [ -n "$user" ]; then
    uid=$(id -u "$user"); home=$(dscl . -read "/Users/$user" NFSHomeDirectory | awk '{print $2}')
    agent="$home/Library/LaunchAgents/com.dragonleap.dragond.plist"
    if [ -f "$agent.disabled-by-daemon" ]; then
        # carry the identity back so the agent keeps the same address
        dst="$home/Library/Application Support/DragonLeap/tailnet/state"
        if [ -d /var/lib/dragonleap/dragond/engine ]; then
            rm -rf "$dst"; mkdir -p "$dst"; cp -Rp /var/lib/dragonleap/dragond/. "$dst/"; chown -R "$user" "$dst"
        fi
        mv "$agent.disabled-by-daemon" "$agent"
        launchctl bootstrap "gui/$uid" "$agent" && echo "Per-user agent restored."
    fi
fi
[ "$purge" = 1 ] && rm -rf /var/lib/dragonleap/dragond /etc/dragonleap/dragond.toml
echo "Removed the daemon."
