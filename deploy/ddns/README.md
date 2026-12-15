# dragonleap-ddns

Keep one DNS name pointed at this host's public address, so a home connection
with a changing (DHCP) address stays reachable by name. First provider:
Cloudflare. The record is DNS-only (`proxied=false`) with a 60–120 s TTL;
proxying would hide the very address this component exists to publish.

Run it on the host whose address you want published (for a home network, the
always-on home relay). Point your relay, SSH and tunnel configs at the name
instead of a literal address.

## How it behaves

- One shot per run (`--config /etc/dragonleap/ddns.env`), driven by a systemd
  timer every 90 s, or `--loop --interval 90` on hosts without systemd.
- Each run: detect the public address (Cloudflare trace, then ipify/icanhazip
  fallbacks), read the current record, and create/update it only when the
  address, TTL or proxied flag differs. Idempotent; self-heals records changed
  or deleted elsewhere.
- IPv4 and optional IPv6. With `IP6=auto` and no public IPv6, any existing AAAA
  record is left alone rather than deleted.
- Retries with backoff on HTTP 429/5xx and network errors. Last-run state is
  written atomically to `/var/lib/dragonleap-ddns/state.json` for observability.
- The token is read from a separate file and never logged. The updater refuses
  a token file readable by group or others.

## Install (systemd)

```sh
sudo ./install.sh                 # installs script, units, example config
sudoedit /etc/dragonleap/ddns.env # zone, record name, token file path
# token file: raw token or CLOUDFLARE_API_TOKEN=... line
sudo install -m600 /dev/stdin /etc/dragonleap/cloudflare.token  # paste, Ctrl-D
dragonleap-ddns --config /etc/dragonleap/ddns.env               # one shot test
sudo ./install.sh                 # re-run enables the timer
```

Token scope in the Cloudflare dashboard: **Zone:Read + DNS:Edit** on the one
zone. Set `DRAGONLEAP_DDNS_ZONE_ID` in the config and **DNS:Edit** alone is
enough (the updater then skips the zone lookup).

## Verify

```sh
systemctl status dragonleap-ddns.timer
journalctl -u dragonleap-ddns.service -n 20
dig +short home.example.com @1.1.1.1
```

Acceptance check: from another machine, change the record's content in the
dashboard to a wrong address (or change the host's public address). Within two
poll intervals the name converges back without manual action.

## Uninstall / rollback

```sh
sudo systemctl disable --now dragonleap-ddns.timer
sudo rm /etc/systemd/system/dragonleap-ddns.{service,timer} /usr/local/bin/dragonleap-ddns
sudo systemctl daemon-reload
```

Config (`/etc/dragonleap/ddns.env`), the token file and state are left in place;
remove them by hand if desired. The DNS record itself is not deleted — remove
it in the dashboard if the name is retired. Rolling back to a literal address
means pointing your configs back at it; nothing else depends on this component.

## Tests

From the repository root: `python3 tests/test_ddns.py` (no network needed).
