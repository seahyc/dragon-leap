# Dragon Leap: coupling audit

Status: 2026-12-15. Scope: the tracked repository at `main` (0.4.1), the abandoned
`ne-scaffold` worktree, and the private reach tooling that currently keeps the Mac
reachable. This document is public-safe: personal hostnames, public addresses, keys and
account IDs are deliberately replaced by placeholders. The concrete values live only in
private operator configuration.

## What the repository is today

Two things share one repo and one brand:

1. **DragonLeap Classic** is a macOS menu-bar app plus a Network Extension system
   extension. It imports ordinary `wg-quick` files, runs one WireGuard exit at a time,
   measures health, and exposes `dragonctl` (CLI + MCP). It brings no servers and has no
   account (`README.md`, `ne/README.md`).
2. **DragonLeap Reach** is private operational tooling: a reverse SSH tunnel from the Mac
   to one or two always-on relays so the Mac stays reachable whichever exit it uses
   (`ne/reach/README.md` in the abandoned `ne-scaffold` worktree; now
   `~/.agents/bin/darwin/dragonleap-reach` plus two launch agents).

The current design draft (`docs/DESIGN.md` on `ne-scaffold`, not on `main`) describes a
much larger policy engine. It is useful prior art, but it is not the Tailscale-replacement
architecture requested now.

Nothing in the tracked tree contains a personal hostname, public address or key. That is
the good news. The coupling is almost entirely in **identity, packaging and private
operational files**, which is fixable without a rewrite.

## Coupling inventory

| # | Coupling | Where | Why it blocks a public product | Severity |
|---|---|---|---|---|
| C1 | Publisher-owned reverse-DNS identity | `ne/project.yml:4` (`bundleIdPrefix`), `:18` (team), `:58`, `:77`, `:105`, `:118`, `:131`; `ne/Shared/Shared.swift:5-6`; `ne/App/DragonLeap.entitlements:13`; `ne/Tunnel/Info.plist:28`; `lib/dragonleap/core.py:28`; `tests/test_engine.py:92` | A user cannot build or sign the app under their own team without editing several files and regenerating the project. The app group and Mach service embed one team ID. | High |
| C2 | Publisher-owned release feed | `ne/project.yml:118` (`SUFeedURL`), `ne/App/Updater.swift:5`, `ne/scripts/release.sh` (`REPO`, feed URL, keychain account), `ne/App/Info.plist:60` | Self-update only works against one GitHub repository and one EdDSA key held in one login keychain. Forks silently do not update, or worse, update from the wrong feed. | High |
| C3 | Brand and UI language baked into code | `ne/App/main.swift` (Chinese menu, 龙 marks), `ne/App/Panel.swift`, `ne/project.yml` (`CFBundleDisplayName`), `ne/launchd/*`, `README.md` | The Chinese-only UI and 龙跳墙 display name are product decisions, not configuration. A public product needs localisation and a neutral default. | Medium |
| C4 | Absolute install and user paths | `ne/scripts/install-app.sh` (`/Applications/DragonLeap.app`, `gui/$(id -u)`), `ne/launchd/com.seahyc.dragonleap.app.plist`, `ne/App/Updater.swift:107`, `ne/App/DragonctlLink.swift`, `bin/dragonctl` (`/Applications/...`), `lib/dragonleap/core.py:42,45` (`~/Library/...`), `lib/dragonleap/routes.py` (`~/Library/...`) | Only works for a GUI login on one Mac with the app in `/Applications`. No Linux, no system daemon, no multi-user. | High |
| C5 | Hard-coded login-item and launchd labels | `ne/launchd/com.seahyc.dragonleap.app.plist:9`, `ne/scripts/install-app.sh`, `ne/App/Updater.swift:107`, private reach agents `com.seahyc.dragonleap.reach*` | Labels are identity. They leak the publisher name into every user's `launchctl` and Login Items, and prevent a neutral or per-user namespace. | Medium |
| C6 | Private reach topology | Not in tracked tree. Private files: `~/.config/dragonleap/reach.env`, `~/.ssh/config`, `~/.ssh/id_ed25519_reach`, `known_hosts_*`, the two launch agents, the relay host's `sshd_reach_config`, and the router's WAN forward. The abandoned worktree has literal hostnames and a fallback address (`ne/reach/README.md`, `ne/reach/reach.sh`). | The Mac's reachability depends on one home WAN address, one home relay, one cloud VM and one Funnel hostname. Any of them changing breaks access, and none of it is installable by another person. | High |
| C7 | Personal infrastructure assumptions | Home relay: key-only `sshd` on an alternate port, three permit-listen ports, a WAN forward. Cloud relay: a second `sshd` behind a vendor TLS tunnel. Router: one port forward. DNS: one personal zone. Tailscale: one tailnet, plus one shared machine that must stay on it. | These are instances, not product primitives. The product needs a relay server package and a generic "bring your own domain" story. | High |
| C8 | Mac-only control plane | `lib/dragonleap/*` shells out to `scutil`, `netstat`, `route`, `ifconfig`, `open dragonleap://`, and reads a Group Container. `ne/Go/via.go` uses `wireguard-go`/`netstack` directly. | There is no daemon, no local API, no Linux path, no device registry, no control plane. The new product cannot be built by extending this shell layer. | High |
| C9 | Secrets and signing keys live on one Mac | Sparkle private key in the login keychain (`ne/README.md`), Developer ID certificate, Apple team, private relay key, Cloudflare token in the owner's vault | Releases and updates are tied to one machine and one person. There is no documented rotation, break-glass or co-maintainer path. | Medium |
| C10 | Tests encode the personal instance | `tests/swift/SelectionTests.swift` uses `de-home`/`de-office`/`oracle`; `tests/test_engine.py` uses the publisher bundle ID and exit names; no relay, DDNS or control-plane tests | Fixtures are mostly illustrative, but the test suite cannot prove a neutral install works, and has no integration test for the reach path. | Medium |
| C11 | Docs promise "no servers, no account" | `README.md` ("There's no account and nothing to rent", "DragonLeap has no servers of its own") | The new product *does* have a control plane and optionally relays. Shipping both under one claim would be false. The docs need a clear split, or a rename of the new product. | High |
| C12 | Abandoned worktree with unique commits | `.worktrees/ne` on branch `ne-scaffold` (remote branch gone) | It contains `DESIGN.md`, `reach/`, cutover scripts and tests that are not on `main`. Keeping it silently splits the source of truth; deleting it loses work. Needs an explicit keep/merge/drop decision. | Medium |

## Non-couplings (things that already generalise)

- The WireGuard config parser and `WireGuardKit` vendor pin are reusable and licensed
  permissively.
- `dragonctl`'s read/propose/change split and MCP interface are a good agent contract and
  should survive the rewrite.
- The layered probe design (DNS → TLS → upload → PMTU) is product-worthy and should move
  into the new daemon unchanged in spirit.
- The reach threat model (key-only relay, one permitted listen port, no inbound ports on
  the Mac) is correct and should become the default for every relay.
- Nothing in the tracked tree leaks a key. Secret handling is already mostly outside the
  repo.

## Open decisions that need the owner

1. **Product split.** Keep DragonLeap Classic (client for your own WireGuard exit) and
   ship the tailnet under a second name, or fold Classic into the tailnet as the "exit"
   feature? The docs cannot honestly claim both "no servers" and "we run your control
   plane".
2. **Control-plane reuse.** Build on Headscale (BSD-3, Tailscale-compatible) or write a
   WireGuard-native control protocol. Reusing Headscale is dramatically cheaper and gives
   MagicDNS, ACLs, pre-auth keys and DERP for free; writing our own is the only way to
   avoid Tailscale-protocol compatibility work forever.
3. **Daemon reuse.** Fork/rebase `tailscaled` (BSD-3) as `dragond`, or build a new daemon
   on `wireguard-go` + `tsnet`/`libtailscale`. The first reaches parity quickly; the second
   is more ownable but re-implements NAT traversal, disco and DERP.
4. **iOS transport.** A `NEPacketTunnelProvider` running the Go engine is the only route to
   whole-device parity. `TailscaleKit`/`tsnet` is in-process only (no system VPN), though it
   is the fastest path to a useful app. WireGuardKit alone cannot speak the Tailscale
   control/DERP protocols. This needs an explicit product decision.
5. **Identity migration.** Moving from `com.seahyc.dragonleap` to a neutral prefix breaks
   existing installs, app groups and the update feed. Plan a one-time migration rather than
   an in-place rename.
