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

**macOS.** `macos/` installs `dragond` as a per-user launch agent: no sudo, and it runs in userspace
mode only (no TUN device, routes or DNS changes), so it sits beside the Tailscale app. Tailscale
publishes release tarballs for Linux only, so build the engine from the pinned tag:

```sh
tailnet/scripts/build-engine-darwin.sh --arch arm64 /tmp/engine     # needs Go and network
(cd tailnet && GOOS=darwin GOARCH=arm64 CGO_ENABLED=0 go build -o build/dragond ./cmd/dragond)
macos/install.sh --bin ../../tailnet/build/dragond --engine-dir /tmp/engine
```

Everything lives in `~/Library/Application Support/DragonLeap/tailnet/` (the app owns its parent
folder) and the log is `~/Library/Logs/DragonLeap/dragond.log`. `dragonctl` finds the socket there
by default on macOS. Transparent access to tailnet names from every app needs TUN mode, which is
not available on macOS yet; until then use the local SOCKS5 proxy. The engine's sha256 is whatever
your toolchain produced (the Go module proxy and checksum database verify the source), so pin it
as `sha256` under `[engine]` in dragond.toml only after you build.

The socket is `0600` root-only unless `api.group` names a group. Pairing keys are read from a
file or stdin and never appear on a command line.

Files here: `dragond.toml.example`, `dragond.service`, `install.sh`.


## Reaching a tailnet service from a tool that cannot use SOCKS5

In userspace mode (always on macOS, and on Linux beside another Tailscale) apps get no network interface, only dragond's
Socket Secure version 5 (SOCKS5) proxy. For a tool with a plain base URL, run a fixed forward:

    dragonctl forward 127.0.0.1:18124 home-pi.dragon.internal:8123

`dragond-forward.service.example` runs it as a hardened service. The listener must be loopback (`--allow-nonloopback` is
the explicit opt-out), and the target is fixed: it is not an open proxy. Check the path with
`curl -i http://127.0.0.1:18124/`.
