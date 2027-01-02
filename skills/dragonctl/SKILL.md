---
name: dragonctl
description: Check or change how this Mac reaches the internet with `dragonctl` (the DragonLeap / DragonLeap app's command line) - which exit it uses, whether it works, and which destinations skip the exit - and read or propose changes to the DragonLeap tailnet (devices, access policy, relays, which layer is failing). Use when a task depends on which network or IP address the Mac uses, when an API seems unreachable, when a tailnet peer cannot be reached, or to judge and propose faster routes from the app's measurements.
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

## Tailnet

`dragond` runs the device's tailnet node; `dragonplane` is the control plane (accounts, devices, access policy). `dragonctl` talks to dragond over its unix socket and to the plane over HTTPS with a bearer token read from a `0600` file. Config: `~/.config/dragonleap/dragonleap.toml` (then `/etc/dragonleap/dragonleap.toml`) with `[plane] url`, `token_file` and `[dragond] socket`; flags `--plane-url --token-file --socket` and the env vars `DRAGONLEAP_PLANE_URL`, `DRAGONLEAP_PLANE_TOKEN_FILE`, `DRAGOND_SOCKET` win over it. Keys and tokens never go on the command line: use `--key-file` / `--key-stdin`, and never paste one into a chat.

### Read (always fine)

| Command | Gives |
|---|---|
| `dragonctl status [--json]` | on a Mac, the Classic status plus a `tailnet` key; on Linux the tailnet status itself. Instant |
| `dragonctl doctor [--json]` | runs every tailnet probe now (10-20 s): a verdict and a fix |
| `dragonctl netmap [--plane] [--json]` | peers this device sees; `--plane` is every device with who can reach it |
| `dragonctl ping <peer>` | direct or through a relay, and the round trip |
| `dragonctl device list [--account A]` / `device show <id>` | devices on the plane |
| `dragonctl acl show` / `acl validate FILE` / `acl proposals` | the policy in force, a dry run, open proposals |
| `dragonctl derp-map` / `audit [--limit N]` / `proposals` | relay regions, who changed what, exit and route proposals waiting |

Add `--json` to any of them. Reading the result of `dragonctl status --json`:
- `failing_layer` is the first layer that is down, in the order `engine`, `auth`, `control`, `derp`, `dns`, `path`; `null` means none. Fix that layer first: `engine` the daemon is not running, `auth` the device needs a pairing key, `control` the plane is unreachable, `derp` no relay answers, `dns` MagicDNS fails, `path` peers are reached only through relays. `suggested_fix` says what to do.
- `health` is `working`, `trouble` (a layer fails but the engine runs), `down` (engine not running), `off` (after `down`) or `unknown`.
- `path.summary` is `direct`, `derp` (relayed), `mixed`, `none` or `no_peers`; `peers[].path` is per peer. Relayed paths work but are slower: say so instead of calling it broken.
- `coexistence.foreign_tailscale: true` means another Tailscale is running on the host; do not touch it.
- If there is no tailnet status at all, the error names the layer that failed (`dragond`, `plane`, `config`).

### Change (only when the user asked)

| Command | Does |
|---|---|
| `dragonctl up --server URL (--key-file F \| --key-stdin)` / `down` / `logout` | join, stop the data plane, forget this device |
| `dragonctl exit set <peer>\|none` | use a peer as the exit node. Interrupts connections: say so first |
| `dragonctl pair [--account A] [--ttl 10m] [--tag t] --key-out FILE` | a single-use pairing key for a new device, written to a `0600` file (never printed to a pipe) |
| `dragonctl device revoke <id> --reason ".."` | remove a device from every netmap |
| `dragonctl acl apply FILE --reason ".."` | apply a policy now (default deny, so a wrong policy cuts people off) |
| `dragonctl account create <name>` | a new account |

### Propose (any time, with evidence)

Agents propose; the user decides. Nothing changes until they approve.

- `dragonctl exit propose <peer> --why "..."`, `dragonctl routes propose <cidr> --why "..."`, `dragonctl acl propose FILE --why "..."` (`--by <you>` names the proposer). Put numbers in `--why`.
- `dragonctl proposals` and `dragonctl acl proposals` list them. `dragonctl approve <id>` / `reject <id>` (ACL proposals: `--acl --reason ".."`) are the user's decision, and they are not in MCP. Do not run them on your own: only after the owner has said yes to that specific change, shown to them, run the approval for that one change instead of handing them the command (any passkey or Touch ID tap stays theirs).

MCP: `dragonctl mcp` serves `status`, `doctor`, `on`, `off`, `routes`, `route_rule`, `route_propose` and, for the tailnet, `tailnet_status`, `tailnet_doctor`, `tailnet_netmap`, `tailnet_ping`, `tailnet_devices`, `acl_get`, `derp_map` (read) and `exit_propose`, `routes_propose`, `acl_propose` (propose). There is no approve, revoke, apply, up or down tool.
