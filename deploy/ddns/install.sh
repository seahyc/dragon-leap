#!/bin/sh
# Install dragonleap-ddns on a systemd host. Run as root from this directory:
#   sudo ./install.sh
# Idempotent: re-running refreshes the script and units but never touches an
# existing /etc/dragonleap/ddns.env or token file.
set -eu

if [ "$(id -u)" != 0 ]; then
    echo "install.sh: run as root" >&2
    exit 1
fi
cd "$(dirname "$0")"

had_config=0
[ -f /etc/dragonleap/ddns.env ] && had_config=1

install -Dm755 dragonleap-ddns /usr/local/bin/dragonleap-ddns
install -Dm644 dragonleap-ddns.service /etc/systemd/system/dragonleap-ddns.service
install -Dm644 dragonleap-ddns.timer /etc/systemd/system/dragonleap-ddns.timer
install -Dm644 README.md /usr/local/share/dragonleap/ddns/README.md
install -Dm644 ddns.env.example /usr/local/share/dragonleap/ddns/ddns.env.example
install -d -m755 /etc/dragonleap
install -d -m750 /var/lib/dragonleap-ddns

if [ "$had_config" = 0 ]; then
    install -m644 ddns.env.example /etc/dragonleap/ddns.env
fi
systemctl daemon-reload

if [ "$had_config" = 1 ]; then
    systemctl enable --now dragonleap-ddns.timer
    echo "Installed. Timer enabled; check: systemctl status dragonleap-ddns.timer"
else
    echo "Installed, not enabled yet."
    echo "1. Edit /etc/dragonleap/ddns.env (zone, record name, token file path)."
    echo "2. Put the API token in the token file, chmod 600, owned by root."
    echo "3. Test once: dragonleap-ddns --config /etc/dragonleap/ddns.env"
    echo "4. Re-run this script to enable the timer."
fi
