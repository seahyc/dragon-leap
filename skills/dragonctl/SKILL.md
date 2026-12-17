---
name: dragonctl
description: Check or change how this Mac reaches the internet with `dragonctl` (the DragonLeap / DragonLeap app's command line) - which exit it uses, whether it works, and which destinations skip the exit. Use when a task depends on which network or IP address the Mac uses, when an API seems unreachable, or to judge and propose faster routes from the app's measurements.
---

# dragonctl

The command line for DragonLeap (DragonLeap), a menu bar app that sends this Mac's traffic through a WireGuard exit the user owns (a home or office router). The user's choice always wins: the app never switches exits or changes routes by itself, and neither should an agent unless asked.

## Read (always fine)

| Command | Gives |
|---|---|
| `dragonctl status [--json]` | the chosen exit and whether it works, in one line. Instant |
| `dragonctl doctor [--json]` | 10-20 s: DNS, AI API hosts, an upload, packet size, conflicts; a verdict and a fix. Run before blaming the network |
| `dragonctl list` | exits |
| `dragonctl roads [--json]` | every road to every exit, with its last round trip, loss, upload and download |
| `dragonctl layers [--json]` | every layer (外罩, e.g. WARP) set up, which one is on, and its numbers on top of the current exit and road |
| `dragonctl roads [--json]` | every road to every exit with round trip, loss, speeds. When anything is lost it also shows loss by packet size (200 to 1400 bytes) and what one TCP stream can reach at that loss: loss that grows with size points at a size limit (a lower MTU helps), loss that is flat points at plain packet loss (repair packets or a split connection help) |
| `dragonctl routes [--json]` | route rules, proposals waiting for the user, and measured TCP connect times direct vs through the exit, per network (ASN) and per place the Mac is (country and gateway), with the apps that use each network |

## Change (only when the user asked)

| Command | Does |
|---|---|
| `dragonctl on <exit>` / `off` | switch. Interrupts every connection on the Mac, including other agents' streams: say so first |
| `dragonctl rule add <example.com \| 1.2.3.0/24 \| AS64500> --why "..." --by <you>` | send it direct, skipping the exit. Reconnects the exit for 1-2 s |
| `dragonctl rule rm <rule>` | remove a rule |
| `dragonctl via <exit> <through\|none>` | a tunnel inside a tunnel: `via home office` reaches home inside the office tunnel. Reconnects the exit if it is running |
| `dragonctl layer <name\|off>` | put a layer on top of the exit (sites see the layer's address, e.g. Cloudflare for `warp`), or none. One at most; refused on a tunnel road. `warp on\|off` is the same as `layer warp\|off` |
| `dragonctl layer add <name> <WireGuard conf>` | register another layer (provider, account or region). Off until someone picks it |
| `dragonctl add <name> <WireGuard conf>` / `remove <name>` | add, replace or delete an exit |

With `via home office`, traffic for `home` travels inside the `office` tunnel. If the outer tunnel drops, traffic stops instead of going round it. Route rules and local traffic still leave through the Wi-Fi the Mac is on.

## Propose (any time, with evidence)

`dragonctl propose <rule> --why "direct 18 ms, exit 420 ms over 3 days; used by the browser" --by <you>` shows a card in the app's panel; the user taps 以后直连 (go direct) or 保持现状 (keep). `dragonctl answer <id> yes|no` relays an answer the user gave you.

How to judge, from `dragonctl routes --json`:
- The app's own heuristic only proposes networks registered in the country the Mac is in. Foreign networks are for you to judge.
- A fast TCP connect is not proof a service works direct: some services allow only certain countries, and some fail after the handshake. Propose only what you know works direct, or test it first (`curl --interface en0 https://host/`).
- Prefer an ASN or domain rule to many addresses. Give numbers in `--why`.
- A domain rule covers that exact name and `www.`, never other subdomains: `example.com` does not cover `api.example.com`. Add the hostname the app really connects to; a name with no address is refused.
- `dragonctl sample` measures now instead of in the next five minutes.

MCP: `dragonctl mcp` serves `status`, `doctor`, `on`, `off`, `routes`, `route_rule`, `route_propose`.
