#!/bin/sh
# Install dragonplane on a systemd host. Run as root from this directory:
#   sudo ./install.sh --bin /path/to/dragonplane --engine-dir /path/to/engine
# --engine-dir is the output of tailnet/scripts/fetch-engine.sh (it holds headscale).
# Idempotent: never overwrites /etc/dragonleap/plane.toml or anything in the state directory.
set -eu
[ "$(id -u)" = 0 ] || { echo "install.sh: run as root" >&2; exit 1; }
bin=; eng=
while [ $# -gt 0 ]; do
    case $1 in --bin) bin=$2; shift 2 ;; --engine-dir) eng=$2; shift 2 ;; *) echo "unknown option $1" >&2; exit 2 ;; esac
done
[ -x "$bin" ] && [ -x "$eng/headscale" ] || { echo "usage: install.sh --bin DRAGONPLANE --engine-dir DIR (with DIR/headscale)" >&2; exit 2; }
cd "$(dirname "$0")"
id dragonplane >/dev/null 2>&1 || useradd --system --home-dir /var/lib/dragonleap/plane --shell /usr/sbin/nologin dragonplane
install -Dm755 "$bin" /usr/local/bin/dragonplane
install -Dm755 "$eng/headscale" /usr/local/lib/dragonleap/headscale
install -Dm644 dragonplane.service /etc/systemd/system/dragonplane.service
install -Dm644 plane.toml.example /usr/local/share/dragonleap/plane/plane.toml.example
install -d -m750 -o root -g dragonplane /etc/dragonleap
install -d -m700 -o dragonplane -g dragonplane /var/lib/dragonleap/plane
sum=$(sha256sum /usr/local/lib/dragonleap/headscale | cut -d' ' -f1)
if [ ! -f /etc/dragonleap/plane.toml ]; then
    sed "s/^sha256 = .*/sha256 = \"$sum\"/" plane.toml.example > /etc/dragonleap/plane.toml
    chown root:dragonplane /etc/dragonleap/plane.toml; chmod 640 /etc/dragonleap/plane.toml
    echo "Installed. Next:"
    echo "1. Edit /etc/dragonleap/plane.toml: public_url, network.base_domain, TLS files (the headscale sha256 is already pinned: $sum)."
    echo "2. sudo -u dragonplane dragonplane config check --config /etc/dragonleap/plane.toml"
    echo "3. sudo systemctl enable --now dragonplane"
    echo "4. sudo -u dragonplane dragonplane token create --config /etc/dragonleap/plane.toml --name admin --preset admin > ~/plane.token; chmod 600 ~/plane.token"
else
    systemctl daemon-reload
    echo "Upgraded binaries and unit; kept /etc/dragonleap/plane.toml. Update headscale.sha256 there if the engine changed ($sum), then: systemctl restart dragonplane"
fi
systemctl daemon-reload
