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

A Tailscale that itself runs with `--tun=userspace-networking` owns no interface, routes or DNS, so it does not
count: `dragond` takes the TUN device and Tailscale keeps serving Funnel and its own SOCKS5 proxy beside it. To
move a Linux host over, set `FLAGS="--tun=userspace-networking --socks5-server=127.0.0.1:1055"` in
`/etc/default/tailscaled`. Also clear its clean-up step (`ExecStopPost=` in a `tailscaled.service` drop-in),
because `tailscaled --cleanup` deletes the routing rules and firewall chains both engines use. Stop Tailscale
before the change so it removes its own, then start it, then restart `dragond`.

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
by default on macOS. The per-user agent cannot make a tunnel device (that needs root), so apps reach the
tailnet only through the local SOCKS5 proxy (or `dragonctl forward`). The engine's sha256 is whatever
your toolchain produced (the Go module proxy and checksum database verify the source), so pin it
as `sha256` under `[engine]` in dragond.toml only after you build.

**macOS, TUN mode (transparent access from every app).** `macos/install-daemon.sh` installs `dragond` as a root
LaunchDaemon: a `utun` device, a route for the tailnet range and a `/etc/resolver` entry for MagicDNS, so
`curl http://host.your.base.domain/` works with no proxy. Binaries go to `/usr/local/lib/dragonleap` (root-owned: root
never runs code from a folder a user can write to), config to `/etc/dragonleap/dragond.toml`, state to
`/var/lib/dragonleap/dragond`, and the socket is `/var/run/dragonleap/dragond.sock` for the `admin` group.

```sh
sudo macos/install-daemon.sh --bin ../../tailnet/build/dragond --engine-dir /tmp/engine
```

If the per-user agent is installed, its device identity (node key, tailnet address) moves to the daemon and the
agent is disabled; `macos/uninstall-daemon.sh` reverses it. `mode = "auto"` keeps the safety rule: if the
Tailscale app or any `tailscaled` is running when `dragond` starts, it stays in userspace mode and changes no
routes or DNS; an explicit `mode = "tun"` beside one is refused.

The socket is `0600` root-only unless `api.group` names a group. Pairing keys are read from a
file or stdin and never appear on a command line.

Files here: `dragond.toml.example`, `dragond.service`, `install.sh`, `dragond-forward.service.example`, and in `macos/`: `install.sh`, `install-daemon.sh`, `uninstall-daemon.sh`.


## Reaching a tailnet service from a tool that cannot use SOCKS5

In userspace mode (always on macOS, and on Linux beside another Tailscale) apps get no network interface, only dragond's
Socket Secure version 5 (SOCKS5) proxy. For a tool with a plain base URL, run a fixed forward:

    dragonctl forward 127.0.0.1:18124 home-pi.dragon.internal:8123

`dragond-forward.service.example` runs it as a hardened service. The listener must be loopback (`--allow-nonloopback` is
the explicit opt-out), and the target is fixed: it is not an open proxy. Check the path with
`curl -i http://127.0.0.1:18124/`.

**TUN mode and loopback-only services.** In TUN mode a connection to this device's tailnet address arrives on that address,
not on `127.0.0.1`, so a service bound to loopback stops answering (userspace mode handed such connections to loopback).
Either bind the service to the tailnet address too, or relay it with no proxy involved:

    dragonctl forward --direct --allow-nonloopback 100.64.0.10:8850 127.0.0.1:8850

The access policy still decides which devices may reach it.

## SSH between your machines

On a host in `tun` mode the names resolve, so `HostName <device>.<base_domain>` in `~/.ssh/config` is
enough. A host in `userspace` mode (beside Tailscale) goes through `dragond`'s SOCKS5 proxy, and keeps
its other paths as fallbacks:

```
Host laptop
    ProxyCommand sh -c 'S=127.0.0.1:1056; if timeout 5 nc -X 5 -x $S -z laptop.dragon.internal 22 2>/dev/null; then exec nc -X 5 -x $S laptop.dragon.internal 22; fi; exec nc %h %p'
```

A jump host in `userspace` mode cannot resolve those names, so a `ProxyJump` through one needs an
address it can reach. Set `HostKeyAlias` to the name already in `known_hosts` when you change `HostName`.
