# Dragon Leap Tailnet: architecture and delivery plan

Status: proposed, 2026-12-15. This is the target for phases 1–5 of the work. It follows
the constraint "replicate Tailscale's architecture, do not reinvent; reuse BSD-licensed
building blocks and own the control plane and apps".

## Reuse decisions (verified)

| Layer | Reuse | Licence | Why |
|---|---|---|---|
| Data plane | WireGuard via `wireguard-go`, or the `tailscaled` engine | MIT / BSD-3-Clause | Already solved, audited, fast. `wireguard-go` is already vendored for the Classic app. |
| NAT traversal, disco, path selection | `tailscaled` / `libtailscale` (`tsnet`) | BSD-3-Clause | Re-implementing this is months of work and the main source of Tailscale's quality. |
| Control protocol | Tailscale control protocol, served by Headscale | BSD-3-Clause | Clients already speak it. Keeps the client side reusable and testable against upstream. |
| DERP relays | Headscale embedded DERP and `cmd/derper` | BSD-3-Clause | Standard protocol, client already speaks it; run our own fleet. |
| iOS embedding | `libtailscale` / `TailscaleKit` | BSD-3-Clause | Gives a real node in-process. Whole-device VPN still needs a Network Extension. |
| MagicDNS, ACL, pre-auth keys | Headscale core, extended by `dragonplane` | BSD-3-Clause | Correct primitives already exist. |

What we write and own:

- `dragonplane`: accounts, device pairing, product API (HTTP + MCP), ACL policy UX, audit,
  MagicDNS record policy, DERP map, pre-auth key lifecycle, usage/health.
- `dragond`: the daemon and its stable local API; health probes; config and state; service
  installation; the adapter that keeps `dragonctl` working.
- `dragonctl`: the CLI/MCP contract, extended with tailnet verbs.
- macOS and iOS apps.
- Relay packaging (`dragonreachd`) and DDNS (`dragonleap-ddns`).
- Packaging, docs, tests.

We do **not** fork the Tailscale protocol or invent a new relay protocol. A future
WireGuard-native control plane is a possible v2, not an MVP.

## Component diagram

```
                    ┌──────────────── dragonplane (control plane) ───────────────┐
                    │ accounts · pairing · device registry · pre-auth keys       │
                    │ netmap · ACL · MagicDNS policy · DERP map · audit          │
                    │ HTTP API · MCP · webhooks                                  │
                    └───────────────┬───────────────────────────┬────────────────┘
                                    │ Tailscale control protocol│ product API/MCP
              ┌─────────────────────┴──────┐        ┌───────────┴────────────┐
              │ dragond (macOS/Linux)      │        │ dragonctl / apps / bots│
              │ wireguard-go/tailscaled    │        └────────────────────────┘
              │ local API · probes · state │
              └───────┬───────────┬────────┘
                      │           │
             direct WireGuard   DERP (home relay, cloud VM, future regions)
                      │           │
              ┌───────┴───────────┴────────┐
              │ other devices: Mac, Linux, │
              │ iPhone, servers            │
              └────────────────────────────┘
```

## Daemon shape

`dragond` is one binary/service per device. It owns:

- node key and device identity (never in a world-readable file);
- the WireGuard device and its peers from the netmap;
- DNS (MagicDNS plus split DNS) and routes;
- exit-node and subnet-router choices;
- health probes: control reachability, DERP reachability, direct path, DNS, a real upload,
  PMTU;
- a local API (Unix socket, authenticated) used by `dragonctl`, the menu bar app and the
  iOS app's helpers;
- state persistence and crash-safe restart;
- service install/uninstall for launchd and systemd.

It does **not** own the account, the ACL or the device list. Those are `dragonplane`.

The first implementation wraps a pinned, rebranded `tailscaled` engine and exposes the
DragonLeap local API. This is the fastest route to parity and keeps the door open to
replacing the engine internals later. The local API is the stable contract; the engine is
an implementation detail.

## Control plane shape

`dragonplane` runs Headscale as a library or as a supervised child, pinned by version and
checksum. Its public surface is ours:

- `POST /v1/accounts` and login/pairing (device code or QR);
- `POST /v1/devices` and `POST /v1/preauth-keys` (short TTL, single use, tagged);
- `GET /v1/netmap` (debug/agent view; clients use the Tailscale protocol);
- `GET/PUT /v1/acl` (typed policy, validated);
- `GET /v1/derp-map`;
- `GET /v1/audit`;
- MCP tools mirroring the above, read-first.

Headscale's own API is not the product API and may change. `dragonplane` is the only
component that talks to it.

## Security model

- One key pair per device; node keys never leave the device.
- Pre-auth keys: short TTL (minutes), single use by default, tagged, revocable; never
  reusable across devices.
- ACL default deny between users; explicit grants; tags for servers.
- Device revocation removes the node from every netmap on the next poll.
- Relay: key-only SSH, one permitted listen port per client, no shell, no agent forwarding,
  no inbound port on client machines.
- Control plane: TLS only; API tokens scoped to account and operation; audit every
  mutation with actor and reason.
- Secrets: `0600`, owned by the service user; never in argv, logs or the repo.
- Coexistence: detect other tunnels/overlays and never stack silently. The shared
  Tailscale machine stays on Tailscale; `dragond` must not disturb it.

## Delivery phases and acceptance

**Phase 0 — DDNS (this branch).** Stable name, 60 s TTL, 90 s poll, updater on the home
relay, relay and SSH configs point at the name. Acceptance: change the WAN address and the
name converges within two polls without manual action.

**Phase 1 — control plane + `dragond` MVP.** *Status 2026-12-18: Linux built and verified by
`tests/tailnet/run.sh`; macOS `dragond`, the cloud relay (region 901) and device-code pairing are
still to do. See `tailnet/README.md`.*
- Pin Headscale and the Tailscale engine.
- `dragonplane`: account, pairing, device registry, pre-auth keys, netmap, ACL, MagicDNS,
  API/MCP.
- `dragond`: Linux first, macOS second; local API; status/doctor; exit and subnet-router
  selection; config/state; install.
- DERP: home relay as region 900, cloud VM as region 901.
- Acceptance: two Linux devices and the Mac join one plane; MagicDNS resolves; traffic
  goes direct when possible and relays when forced; `dragonctl status --json` reports path,
  health and failing layer; revocation works.

**Phase 2 — migrate personal devices.** Mac, Linux laptop, home relay and the VM join the new
plane. The shared Tailscale machine stays on Tailscale. Dual-stack is supported by keeping
the Tailscale interface and its routes/DNS separate from `dragond`'s.
Acceptance: every personal service is reachable through the new plane with Tailscale off on
the personal devices; the shared machine is unaffected.

**Phase 3 — iOS MVP.** Pair, connect, status/doctor, MagicDNS, exit choice, on-demand,
Shortcuts/App Intents. Whole-device parity only with a Network Extension; otherwise label
the in-process version accurately.
Acceptance: TestFlight build pairs by QR, reaches a named Mac service, and shows the same
path/health data as `dragonctl`.

**Phase 4 — retire Tailscale from personal devices.** Uninstall after a documented
fallback window; keep the shared machine; keep a tested fallback path (relay + SSH) in case
the control plane is down.
Acceptance: personal devices have no Tailscale service, unit, route or DNS residue; the
fallback is exercised.

**Phase 5 — public product.** Neutral identity, installers, docs, onboarding, CI,
release/rollback, support boundaries.

## Risks and open questions

- Pin and rebase cadence for Headscale and the Tailscale engine; track CVEs.
- Headscale is not a library-first project; decide early between "supervised child" and
  "forked module", and keep the product API in front either way.
- iOS Network Extension entitlement is the long pole; start the Apple request before
  promising parity.
- Tailscale's own control protocol is not a stable public standard. Pinning is mandatory,
  and a compatibility test suite against the pinned version is part of CI.
- The shared development machine must keep Tailscale; the migration must never touch its
  routes or DNS.
