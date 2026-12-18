# dragond (device daemon)

One service per device. It supervises a pinned Tailscale engine with its own state directory,
socket and UDP port (41642, not Tailscale's 41641), and serves the DragonLeap local API on a unix
socket that `dragonctl` uses.

```sh
tailnet/scripts/fetch-engine.sh /tmp/engine
(cd tailnet && make build)
sudo ./install.sh --bin ../../tailnet/build/dragond --engine-dir /tmp/engine
sudo systemctl enable --now dragond
# on a machine with plane access:  dragonctl pair --account me --key-out key.txt
dragonctl up --server https://plane.example.com --key-file key.txt --hostname laptop
dragonctl status            # path, health, and the failing layer if there is one
dragonctl doctor            # slower active probes
```

**Coexistence.** If another Tailscale already owns the host's interface and routing rules,
`dragond` runs the engine in userspace-networking mode: no TUN device, no routes, no DNS changes.
You reach the tailnet through a local SOCKS5 proxy (`127.0.0.1:1056` by default) and `dragonctl`
works as usual. Setting `engine.mode = "tun"` explicitly on such a host is refused rather than
stacked. Without another Tailscale, `auto` uses a TUN device when it has root.

Run under `sudo`, `dragonctl up` refuses a key file owned by another user (so a root run cannot be tricked into
reading someone else's file); pipe the key instead: `cat key | sudo dragonctl up --server URL --key-stdin`.

The socket is `0600` root-only unless `api.group` names a group. Pairing keys are read from a
file or stdin and never appear on a command line.

Files here: `dragond.toml.example`, `dragond.service`, `install.sh`.
