# DragonLeap

A Mac menu bar app for using your own router as a VPN, over WireGuard.

I built it because my VPN would say "connected" while nothing was getting through, usually halfway through a long job. DragonLeap checks that traffic is really passing and tells you when it stops.

It connects to a WireGuard server you already run: the one in your home or office router, a Raspberry Pi, or a small cloud machine. There's no account and nothing to rent.

## What you can do with it

- Use public Wi-Fi with everything encrypted between your Mac and your router.
- Reach your NAS, printer or dev box at home or at work.
- Keep the same IP address for services that only let registered addresses in.
- Watch loss, latency and packet size during long uploads or AI agent runs.

## What you need

- A Mac on macOS 14 (Sonoma) or later.
- A WireGuard server you own or are allowed to use. UniFi, OPNsense, pfSense, MikroTik, GL.iNet and others have one built in. [wg-easy](https://github.com/wg-easy/wg-easy) and [PiVPN](https://pivpn.io) set one up on a spare machine.
- A WireGuard client file (`something.conf`) from that server.

## Install

1. Download the `.dmg` from the [latest release](https://github.com/seahyc/dragon-leap/releases/latest) and drag DragonLeap into Applications. The app is notarized by Apple and updates itself.
2. Open it. A 龙 (dragon) appears in the menu bar.
3. Allow the network extension in System Settings › General › Login Items & Extensions › Network Extensions.
4. Right-click the 龙, choose 添加出口… (Add exit) and pick your `.conf` file. The exit takes the file's name. Allow the VPN configuration when macOS asks.

## How it behaves

- **You choose, it never switches.** If an exit stops answering, a card names another that worked recently and waits for you.
- **Fits the packet size to the network.** Some networks drop large packets, so pages load but uploads stall. DragonLeap measures and adjusts.
- **Local traffic stays local** (optional). Addresses in the country you are in go straight out over the local network, which is faster for nearby sites.
- **Suggests shortcuts.** When a service is clearly faster without the tunnel, it asks before adding a direct route. You can add rules yourself for a domain, an address range or a network (ASN).
- **An optional outer layer (外罩).** Any WireGuard config can be registered as a layer (`dragonctl layer add`), for example Cloudflare WARP. Pick one, or none, in the panel; sites then see the layer's address instead of your exit's. Off unless you choose it.
- **A tunnel inside a tunnel.** `dragonctl via home office` reaches one exit through another, for example when one network only admits traffic from the other.

## For AI agents: `dragonctl`

My coding agents kept blaming the API when the Wi-Fi was dropping packets. `dragonctl status` tells them which it is, and they can suggest a fix for you to approve.

```sh
dragonctl status        # which exit, is it working, packet size, loss
dragonctl doctor        # a thorough check with a verdict and a suggested fix
dragonctl on home       # use the exit called "home"
dragonctl off           # go direct
dragonctl routes        # rules, open suggestions, timings
dragonctl propose example.com --why "direct 20 ms, exit 400 ms"
```

It is also an MCP server:

```json
{ "mcpServers": { "dragon-leap": { "command": "dragonctl", "args": ["mcp"] } } }
```

[`skills/dragonctl/SKILL.md`](skills/dragonctl/SKILL.md) tells an agent how to use it: it reads freely, proposes with evidence, and changes things only when you ask.

## Words in the app

The menus are in Chinese for now.

| In the app | Means |
|---|---|
| 出口 | Exits |
| 添加出口… / 移除出口 | Add exit… / Remove exit |
| 本地流量直连 | Local traffic stays local |
| 路由规则 / 添加直连规则… | Route rules / Add a direct rule… |
| 有条近路 | There's a shorter road |
| 以后直连 / 保持现状 | Go direct from now on / Keep as is |
| 原地不动 | Stay put |
| 退出DragonLeap | Quit DragonLeap |

## Privacy

- Your traffic goes only to the servers you add. DragonLeap has no servers of its own and collects nothing.
- It downloads public lists: address ranges by country from [ipdeny.com](https://www.ipdeny.com), network owners from [iptoasn.com](https://iptoasn.com), and the current country from [Cloudflare's trace page](https://www.cloudflare.com/cdn-cgi/trace).
- Route timings stay on your Mac.
- The app checks this repository's releases for signed updates.

## Use it lawfully

DragonLeap is a WireGuard client for your own servers. It provides no servers and no service. You are responsible for following the laws where you are and the rules of the networks you use.

## Build from source

You need Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and Go.

```sh
cd ne
scripts/fetch-wireguardkit.sh
xcodegen generate
xcodebuild -project DragonLeap.xcodeproj -scheme DragonLeap -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

Running it needs a signed build, because system extensions need an Apple Developer team. See [ne/README.md](ne/README.md). Tests: `ne/scripts/test.sh`.

## License

MIT. DragonLeap uses [WireGuardKit and wireguard-go](https://git.zx2c4.com/wireguard-apple) (MIT). WireGuard is a registered trademark of Jason A. Donenfeld.
