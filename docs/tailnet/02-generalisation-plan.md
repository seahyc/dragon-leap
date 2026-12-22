# Dragon Leap: public-product generalisation plan

Status: 2026-12-15. Companion to `01-coupling-audit.md`. Ordered so that each step is
useful on its own and does not require a big-bang rename.

## Principles

1. **Configuration is the product.** Every personal value (domain, relay, zone, port,
   token path, team, feed) comes from a config file or environment. Code and docs ship
   placeholders only.
2. **Separate the three products.** Classic (client for an existing WireGuard exit),
   Relay (reachability), and Tailnet (control plane + mesh). One repo may hold all three,
   but each has its own install and its own promises.
3. **Secure defaults.** Key-only relays, no inbound ports on client machines, short-lived
   single-use pre-auth keys, per-device keys, least-privilege tokens, `0600` secret files,
   systemd/launchd sandboxing.
4. **Every change is verifiable.** A unit test for parsing and planning, an integration
   test for the network path, and a documented rollback.
5. **Do not fork for its own sake.** Reuse BSD-3 building blocks (wireguard-go,
   tailscaled, Headscale, derper, libtailscale) and own the control plane, the local API,
   the apps and the product surface.

## Workstreams and order

### G0. Configuration and secret boundaries (first)

- Add a single schema: `~/.config/dragonleap/dragonleap.toml` (client) and
  `/etc/dragonleap/*.env` or `/etc/dragonleap/config.toml` (daemons). Provide
  `dragonleap config init`, `config check` and `config show --redacted`.
- Precedence: flags > environment > user config > system config > built-in defaults.
- Validate on load; refuse unknown keys and insecure file modes.
- Move every private value out of scripts. Ship `*.example` files next to each component.
- **Acceptance:** a fresh clone builds and runs with no private values; `config check`
  rejects a world-readable token file; no secret appears in `config show` or logs.

### G1. Neutral identity and migration

- Introduce build-time `PRODUCT_BUNDLE_PREFIX`, `DEVELOPMENT_TEAM`, `APP_GROUP`,
  `MACH_SERVICE`, `URL_SCHEME`, `UPDATE_FEED`, `SPARKLE_PUBLIC_KEY`, defaulting to neutral
  values (`dev.dragonleap`, no team, `group.dev.dragonleap`).
- Keep `com.seahyc.*` only as a documented legacy identity for the current installed app.
- Write a migration: export exits and rules, install the new app, import, remove the old
  login item and app, keep the old feed alive for one release window.
- **Acceptance:** a fork can build, sign, install and self-update by setting four values.

### G2. Relay as a product (`dragonreach` + `dragonreachd`)

- Client: `dragonreach` reads a list of relays from config, keeps one reverse tunnel per
  relay, tries them in order, and reports state through the local API. No hard-coded
  hostnames; no `dig`-only resolution; supports DNS, explicit address and IPv6.
- Server: `dragonreachd` installer for a Linux box: dedicated `reach` user, key-only
  `sshd` on a configurable port, per-client `permitlisten` ports, optional public TLS
  front (Funnel, Cloudflare Tunnel, or a normal reverse proxy), firewall notes, health
  check, systemd unit, uninstall.
- Home relay and cloud relay become two configured instances.
- **Acceptance:** on a clean Ubuntu/Armbian host, `install.sh` plus a generated client
  config produces a working reverse tunnel; a second relay is a config entry, not a code
  change.

### G3. Dynamic DNS as a component (`dragonleap-ddns`)

- Provider adapter interface; Cloudflare first, with a configurable zone ID, record name,
  TTL (60–120 s), proxied=false, IPv4 and optional IPv6.
- Poll 1–2 minutes with a systemd timer, idempotent, rate-limit aware, atomic state,
  root-only token file, no token in logs.
- **Acceptance:** change the public address; the record converges within two poll
  intervals; the token cannot be read by a non-root user; the unit survives reboot.

Status: implemented in this branch under `deploy/ddns/` (see its README).

### G4. Tailnet control plane (`dragonplane`) and daemon (`dragond`)

- Baseline: a pinned Headscale (BSD-3) as the Tailscale-compatible control core, wrapped by
  a thin `dragonplane` service that owns accounts, device pairing, API/MCP, MagicDNS
  policy, audit and the DERP map. Do not expose Headscale's internals as the product API.
- `dragond` is the client daemon. Recommended first implementation: a pinned/rebaseable
  build of the open-source Tailscale engine (`tailscaled`/`tsnet`, BSD-3) with a stable
  DragonLeap local API, health probes and the existing `dragonctl` contract. This reaches
  parity on NAT traversal, disco, DERP, MagicDNS, ACL and exit nodes without re-inventing
  them.
- `dragonctl` gains the tailnet verbs (`up`, `down`, `status`, `netmap`, `device`, `acl`,
  `serve`) while keeping today's read-first, propose-before-change behaviour.
- **Acceptance:** two devices join with a single-use pre-auth key, see each other on
  MagicDNS, pass traffic direct or via DERP, and `dragonctl status --json` reports the path
  and the failing layer. A revoked device disappears from every netmap within one poll.

Status: Linux `dragonplane`, `dragond` and the `dragonctl` verbs are implemented under `tailnet/`
(see `docs/tailnet/04-phase1-interfaces.md`). Still open: macOS `dragond`, device-code pairing,
`serve`, subnet-route approval.

### G5. Relay fleet

- Headscale's embedded DERP for the first region, `derper` for additional regions.
- Home relay is the bootstrap region; cloud VM is the second. Clients measure and choose.
- **Acceptance:** with direct connectivity blocked, two devices still connect through a
  configured relay; with the home relay down, the cloud relay takes over.

### G6. Apps

- macOS: keep the existing menu bar UX, but make it a client of `dragond`'s local API
  instead of owning the only engine. The system extension becomes one data-plane option,
  not the control plane.
- iOS: decision required (see audit, open decision 4). For whole-device parity, a
  `NEPacketTunnelProvider` embedding the Go engine; for a fast useful MVP, `TailscaleKit`
  (in-process, no system VPN). Do not claim parity for the in-process version.
- Both apps: pairing (QR/deep link), on-demand, App Intents/Shortcuts, status/doctor,
  exits, home link, reach, DNS, bypass.
- **Acceptance:** a non-technical user can pair a phone and reach a named service on the
  Mac without editing a config file.

### G7. Packaging, release and operations

- Homebrew tap, notarized DMG, `.deb`/`.rpm`, systemd and launchd installers.
- Signed releases; reproducible build notes; SBOM; `LICENSE`/`NOTICE` for reused BSD code.
- Update and rollback procedure; key rotation and break-glass docs.
- CI: unit, contract, two-node integration (network namespaces or containers), no access
  to personal infrastructure.
- **Acceptance:** install, upgrade, rollback and uninstall are each one documented command
  on macOS and Linux.

## Public/private boundary

```
repo/                     public, placeholders only
  deploy/<component>/     installers + *.example config
  docs/                   public design and onboarding
~/.config/dragonleap/     private client config (0600)
/etc/dragonleap/          private daemon config (root, 0600 for secrets)
```

Never commit: real domains, public addresses, relay hostnames, tokens, keys, account IDs,
team IDs, personal zone IDs, or the contents of `reach.env`. The audit's concrete values
stay in the owner's vault and private config.

## Gap plan (what is missing, in order)

| Gap | Current | Target | First verifiable step |
|---|---|---|---|
| DDNS | none; access depends on a DHCP address | stable name, 60–120 s TTL, self-healing updater | `deploy/ddns` + live record |
| Relay install | hand-built on one host | one-command server, config-driven client | G2 installer + integration test |
| Control plane | none | Headscale-backed `dragonplane` with pairing, ACL, MagicDNS, API/MCP | two devices join a test plane |
| Daemon | app-only, macOS-only | `dragond` on Linux/macOS, local API, probes | `dragond` reports the same status contract as `dragonctl` |
| DERP | vendor Funnel workaround | own fleet, home + cloud | forced-relay test |
| iOS | none | pairing + tunnel + parity features | TestFlight build on a personal team |
| Identity | publisher IDs | neutral, configurable | fork build with four values |
| Tests | logic only | unit + contract + two-node integration | `make test` in CI |

## Risks

- **Tailscale compatibility drift.** Pinning and a rebase cadence are mandatory; track
  upstream security releases. A fork that stops rebasing becomes a liability.
- **Apple entitlements.** Whole-device iOS VPN needs a paid team and an approved Network
  Extension entitlement. Budget for review time; do not promise a ship date before the
  entitlement exists.
- **Exit-node and subnet-router semantics** are the most likely parity gaps; test them
  explicitly against Tailscale behaviour.
- **Two products, one brand.** The "no servers, no account" promise must not leak into the
  tailnet docs. Decide the naming before any public launch.
