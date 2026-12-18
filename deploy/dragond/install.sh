#!/bin/sh
# Install dragond on a systemd host. Run as root from this directory:
#   sudo ./install.sh --bin /path/to/dragond --engine-dir /path/to/engine
# --engine-dir is the output of tailnet/scripts/fetch-engine.sh (dragond-engine, dragond-engine-cli).
# Idempotent: never overwrites /etc/dragonleap/dragond.toml or the device's state.
set -eu
[ "$(id -u)" = 0 ] || { echo "install.sh: run as root" >&2; exit 1; }
bin=; eng=
while [ $# -gt 0 ]; do
    case $1 in --bin) bin=$2; shift 2 ;; --engine-dir) eng=$2; shift 2 ;; *) echo "unknown option $1" >&2; exit 2 ;; esac
done
[ -x "$bin" ] && [ -x "$eng/dragond-engine" ] && [ -x "$eng/dragond-engine-cli" ] || { echo "usage: install.sh --bin DRAGOND --engine-dir DIR" >&2; exit 2; }
cd "$(dirname "$0")"
install -Dm755 "$bin" /usr/local/bin/dragond
install -Dm755 "$eng/dragond-engine" /usr/local/lib/dragonleap/dragond-engine
install -Dm755 "$eng/dragond-engine-cli" /usr/local/lib/dragonleap/dragond-engine-cli
install -Dm644 dragond.service /etc/systemd/system/dragond.service
install -Dm644 dragond.toml.example /usr/local/share/dragonleap/dragond/dragond.toml.example
install -d -m755 /etc/dragonleap
[ -f /etc/dragonleap/dragond.toml ] || install -m644 dragond.toml.example /etc/dragonleap/dragond.toml
systemctl daemon-reload
echo "Installed. Another Tailscale on this host is detected automatically and dragond then runs in userspace mode."
echo "1. sudo systemctl enable --now dragond"
echo "2. dragonctl up --server https://PLANE --key-file KEYFILE   (key from \`dragonctl pair\`)"
echo "3. dragonctl status"
