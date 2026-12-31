# Wi-Fi watchdog

For a headless machine on Wi-Fi (`home-pi`, netplan with systemd-networkd). Every minute it pings the
gateway. Every third failure restarts Wi-Fi. After 10 failures it reboots; if reboots do not help, the
next ones wait 30, 90, then 180 checks. A reachable gateway resets everything.

The outside half is `dragonleap-uptime` ([../check](../check/README.md)), which messages the owner when
the machine stays offline.

```sh
install -m 0755 wifiwatch /usr/local/sbin/
install -m 0644 -t /etc/systemd/system wifiwatch.service wifiwatch.timer
systemctl daemon-reload && systemctl enable --now wifiwatch.timer
journalctl -u wifiwatch
```
