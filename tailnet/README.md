# DragonLeap Tailnet

A private network across your own devices, on a control plane you run. It follows Tailscale's
architecture and reuses its open-source parts instead of re-inventing them.

> **What this is, and is not.** DragonLeap operates no servers: you run `dragonplane` yourself.
> That is different from the Mac app, which needs no server and no account at all. The two
> products make different promises; see [the product brief](../docs/tailnet/00-product-brief.md).

| Part | What it is | Built on |
|---|---|---|
| `dragonplane` | Control plane: accounts, pairing, devices, ACLs, MagicDNS and relay policy, audit, HTTP API and MCP | a pinned [Headscale](https://github.com/juanfont/headscale) (BSD-3-Clause), supervised as a child. Its own API is never exposed |
| `dragond` | Device daemon: a stable local API, health probes that name the failing layer, config and state | a pinned Tailscale engine (`tailscaled`, BSD-3-Clause) that it supervises. WireGuard, NAT traversal, disco and DERP are the engine's |
| `dragonctl` | CLI and MCP for both, read-first and propose-before-change | the existing `dragonctl`, extended |

Interfaces: [docs/tailnet/04-phase1-interfaces.md](../docs/tailnet/04-phase1-interfaces.md).
Architecture: [docs/tailnet/03-tailnet-architecture.md](../docs/tailnet/03-tailnet-architecture.md).

## Pins and licences

`engine.lock` pins the engine versions and sha256 checksums. `scripts/fetch-engine.sh OUTDIR`
downloads and verifies them; `dragonplane` refuses to start Headscale if its checksum differs from
`headscale.sha256` in the config. Headscale and Tailscale are downloaded at install time, not
bundled in this repository, and keep their own BSD-3-Clause licences. Bump the pins together and
re-run the integration test. Track their security releases: a fork that stops rebasing is a
liability.

## Build and test

```sh
cd tailnet
make build          # static binaries in build/
make test           # Go unit tests, plus the Python tests for dragonctl
make integration    # real plane + real nodes in Docker (needs docker, go, openssl)
```

The integration run starts a plane and six nodes in containers, each with its own network
namespace. It checks joining with single-use keys, MagicDNS, direct and relay-only traffic,
`dragonctl status --json` naming the failing layer, default-deny ACLs with propose-then-approve,
MCP scopes, revocation, an extra relay region, and coexistence with another Tailscale. It never
touches the host's interfaces, routes or DNS.

## Install

[deploy/plane](../deploy/plane/README.md) for the control plane, [deploy/dragond](../deploy/dragond/README.md)
for a device. Linux first; macOS is Phase 2.

## What it does not do yet

Phase 1 covers Linux devices and a single-host plane. Still to come, in order: macOS `dragond`,
the relay fleet (`derper` in a second region, G5), the relay-reach installer (G2), device-code
pairing (today pairing is a single-use pre-auth key), subnet-route approval in the API, `serve`,
iOS, and packaging. No rate limiting on the product API yet: put the plane behind a proxy that
has it if it is exposed to the internet.
