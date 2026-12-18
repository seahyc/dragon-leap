# DragonLeap tailnet: product brief

Status: 2026-12-18. Resolves the three open *product* decisions from `01-coupling-audit.md`.
The technical reuse decisions (Headscale core, pinned `tailscaled` engine, DERP, WireGuard)
are settled in `03-tailnet-architecture.md` and are not reopened here.

Each decision has a recommended default, which the build follows until the owner says
otherwise, and a note on who decides.

## 1. One brand or two? (needs the owner)

**Default: one brand, two products, and each product makes only its own promise.**

| | DragonLeap (today, the Mac app) | DragonLeap Tailnet |
|---|---|---|
| What it is | A client for a WireGuard exit you already run | A private network across your devices, with a control plane |
| Servers | None. No account. | `dragonplane` (control plane) and `dragond` (device daemon). You run `dragonplane` yourself. |
| Promise | "No servers, no account." | "Tailscale's architecture on a control plane you own. DragonLeap runs nothing for you." |

The honest sentence is **"DragonLeap operates no servers"**. That stays true for both products
because the Tailnet is self-hosted. The sentence **"no servers at all"** is true only of the
Mac app and must not appear in any Tailnet doc. A hosted control plane, if one is ever sold,
is a separate decision and would need its own privacy page.

Why not two brands: the two share the exit and health-check engine, the `dragonctl` agent
contract and the menu bar app, and a second name doubles the naming and trademark work. Why
not fold the Mac app into the Tailnet: its "bring your own router, nothing to run" simplicity is
the reason people try it. Longer term the app gains a Tailnet mode (workstream G6), and the
Mac app's exit becomes one data-plane option inside it.

Needs the owner because it is the name of the thing. If the answer is "two brands", nothing
built in Phase 1 changes: component names (`dragonplane`, `dragond`) are internal.

## 2. iOS scope (needs the owner: Apple team and spend)

**Default: ship an in-process MVP first, request the whole-device extension in parallel, and
label the difference plainly.**

- **MVP (`TailscaleKit`, in-process).** The app is a real node on the tailnet. It can reach
  tailnet services from inside the app, from Shortcuts and App Intents, and through an
  in-app proxy. It does **not** carry the phone's other apps' traffic, so it is not a system
  VPN and must not be described as one. It builds with a personal team, so it can start now.
- **Parity (`NEPacketTunnelProvider` embedding the Go engine).** Whole-device tunnel, exit
  nodes, on-demand. It needs a paid Apple Developer team with the Network Extension
  capability on the App ID, and App Store review of a VPN app (Apple expects an
  organisation account and a stated purpose). Treat the review as unverified until tried, and
  promise no date before the entitlement exists.

Parity is Phase 3's stretch goal, not its acceptance test. Phase 3 acceptance stays "pairs by
QR, reaches a named Mac service, shows the same path and health data as `dragonctl`", which
the in-process app can meet. The owner decides whether to start the paid-team and entitlement
request now (cost: the annual fee and review time) or after the MVP proves useful.

## 3. Who is it for? (needs the owner to confirm)

**Default: people who run their own machines and their own coding agents, alone or in a
team of up to a few dozen, and who want Tailscale's connectivity on a control plane they own.**

The first user is the owner: a laptop that travels, a home relay, a cloud box, and agents that
need to reach them reliably. The public user is the same person with different machines:

- the developer or small team running remote dev boxes and long-running agents, who today
  either pay for Tailscale or run Headscale by hand;
- the traveller on hostile or flaky networks, who needs to be told *which layer* failed, not
  "VPN connected";
- the self-hoster who wants the installer, the API and the agent contract, not a bare config
  file.

What sets it apart from plain Headscale is the product around it, not new network code:
an agent-native surface (HTTP API, MCP, `dragonctl status --json` that names the failing
layer), propose-before-change for risky edits, short-lived single-use pairing, and the
coexistence rule below.

**Not a target at launch:** enterprises that need SSO, SCIM and compliance reports; people who
want a hosted service with nothing to run; anyone who needs Tailscale features we do not
ship (Funnel, Taildrop, SSH). Say so in the README.

**Coexistence is a product promise.** `dragond` never stacks silently on another overlay.
Where a Tailscale install already owns the host's interface and routing rules, `dragond` runs
its engine in userspace-networking mode and touches no routes or DNS, so the two coexist. The
shared Tailscale machine in the owner's setup keeps Tailscale and does not need `dragond`.

## What the owner needs to decide

| # | Decision | Default we build against | Cost of being wrong |
|---|---|---|---|
| 1 | One brand, two products | Yes | A rename of docs and the repo description. No code. |
| 2 | iOS: MVP now, extension in parallel | Yes, plus start the paid-team request when ready | Phase 3 scope changes; Phase 1 is unaffected. |
| 3 | Positioning: self-hosting developers and agent users | Yes | Marketing copy only. |

All three can be answered after Phase 1. None blocks it.
