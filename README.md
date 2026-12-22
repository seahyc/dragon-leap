<p align="center"><img src="docs/images/hero.png" alt="DragonLeap: the panel hanging from the 龙 in the menu bar, connected home through a relay, with a suggestion to send a CDN direct" width="100%"></p>

# DragonLeap

DragonLeap is a menu bar app for macOS that sends your Mac's internet through a router you already own, over WireGuard. Your home router, your office router, a Raspberry Pi under the TV. Sit in a hotel or on café Wi-Fi abroad and your Mac reaches the internet the way it does at home.

I built it for myself. I spend long stretches on hotel and café Wi-Fi, and my coding agents run requests that last for hours. One dropped connection throws away the whole request. A VPN can say "connected" while nothing gets through, so DragonLeap checks that an exit actually carries traffic and tells you when it doesn't.

There are no servers to rent and no accounts. The app talks only to routers you add. There's a short write-up with more pictures on the [project page](https://seahyingcong.com/making/dragonleap/).

<p align="center">
  <img src="docs/images/panel-light.png" alt="The panel: connected to 家 (home) through a relay, other exits below, and one row per road with its round trip and loss" width="290">
  &nbsp;&nbsp;
  <img src="docs/images/panel-dark.png" alt="The same panel in dark mode" width="290">
</p>

## What you need

- A Mac on macOS 14 (Sonoma) or later.
- A WireGuard server you own. Many routers have one built in: UniFi, OPNsense, pfSense, MikroTik, GL.iNet, Firewalla, ASUS and Synology all do. You can also run one on a Raspberry Pi or a spare computer with [wg-easy](https://github.com/wg-easy/wg-easy) or [PiVPN](https://pivpn.io).
- One WireGuard client file from that server (`something.conf`). Routers usually call this "add a client" or "add a peer", then "download config".

## Install

1. Download the `.dmg` from the [latest release](https://github.com/seahyc/dragon-leap/releases/latest). The app is notarized by Apple, and it keeps itself up to date after this.
2. Open it and drag DragonLeap into Applications.
3. Open DragonLeap. A red 龙 (dragon) appears in your menu bar.
4. macOS asks you to allow the network extension. Open System Settings › General › Login Items & Extensions › Network Extensions and switch DragonLeap on.

## Add your first exit

An exit is a way out to the internet. Each router you add is one exit.

1. Right-click the 龙 and choose 添加出口… (Add exit).
2. Pick the `.conf` file from your router. The exit takes the file's name, so `home.conf` becomes "home".
3. macOS asks once to allow a VPN configuration. Click Allow.

Click the 龙 again and flip the switch. The header turns red and gold, and the line under it tells you how fast the exit is answering.

## How it works

<p align="center"><img src="docs/images/how-it-works.png" alt="Two roads out of your Mac: local sites go direct over the local network, everything else goes through a WireGuard tunnel to your home router" width="100%"></p>

DragonLeap gives your Mac two roads.

Sites hosted in the country you're in, like a local bank or a maps app, go straight out over the local network. Sending them on a round trip through your exit would only make them slow. DragonLeap works out where you are from Cloudflare's trace page, then loads that country's address list from [ipdeny.com](https://www.ipdeny.com). This works in any country and you can switch it off (right-click › 本地流量直连).

Everything else goes through an encrypted WireGuard tunnel to your router, and from there to the internet. To the rest of the world you look like you're at home.

The app also works out the packet size for each network. Some hotel networks quietly drop large packets, which is why big uploads stall while web pages load fine. About ten seconds after you connect, DragonLeap tests how big a packet gets through and sets the tunnel to match. It remembers the answer for that network.

An exit can also have an IPv6 front door: an `# Endpoint6 = host:port` line in its file, or `dragonctl endpoint6 home home6.example.com:51820`. When the network you're on has IPv6, DragonLeap dials that address; if the handshake doesn't land within eight seconds it falls back to IPv4 and notes the failure for that network.

## It asks, it doesn't switch

<p align="center">
  <img src="docs/images/proposal-light.png" alt="A green card in the panel: 有条近路 (there's a shorter road) to Example CDN AS64500, direct 38 ms versus 290 ms through the exit, with buttons 以后直连 and 保持现状" width="290">
  &nbsp;&nbsp;
  <img src="docs/images/trouble-light.png" alt="A gold card: 家 (home) isn't answering, 公司 (work) worked a day ago, you decide" width="290">
</p>

While you use your Mac, DragonLeap times the services you talk to, both directly and through your exit, on the network you're on. When a service is clearly faster direct, a card appears: 以后直连 (go direct from now on) or 保持现状 (keep things as they are). A service that answers in 38 ms directly and 290 ms through your exit is the kind of gap it looks for.

If your exit stops answering, a gold card names the exit that worked most recently and waits for you. DragonLeap never changes exits or routes on its own.

You can add rules yourself too. Right-click › 路由规则 › 添加直连规则… sends a website (`example.com`), an address range (`1.2.3.0/24`) or a whole network (`AS12345`) direct.

## For AI agents: `dragonctl`

<p align="center"><img src="docs/images/agents.png" alt="A terminal: an agent runs dragonctl status, sees 25% packet loss, reads dragonctl routes, and proposes a direct route that waits in the menu bar for approval" width="100%"></p>

Agents are bad at telling "the API is down" from "the hotel Wi-Fi is dropping a quarter of my packets". `dragonctl` gives them the answer in one line, and lets them suggest a fix that you approve in the menu bar.

`dragonctl` comes inside the app. On first launch the app links it into `/opt/homebrew/bin`, `/usr/local/bin` or `~/.local/bin`, whichever it can write to, and it updates whenever the app does.

```sh
dragonctl status        # which exit, is it working, packet size, loss (instant)
dragonctl doctor        # a slower, thorough check with a verdict and a suggested fix
dragonctl on home       # go out through "home"
dragonctl off           # go direct
dragonctl routes        # rules, open suggestions, direct-vs-exit timings
dragonctl propose example.com --why "direct 20 ms, exit 400 ms"   # ask the user in the panel
```

It's also an MCP server for Claude Code, Codex and other agents:

```json
{ "mcpServers": { "dragon-leap": { "command": "dragonctl", "args": ["mcp"] } } }
```

[`skills/dragonctl/SKILL.md`](skills/dragonctl/SKILL.md) tells an agent how to use it. The rule it follows: the app collects the data, agents read it and propose changes, and only you approve them.

## Words in the app

The menus are in Chinese for now. Here's what they say:

| In the app | Means |
|---|---|
| 出口 | Exits |
| 添加出口… / 移除出口 | Add exit… / Remove exit |
| 本地流量直连 | Local traffic stays local |
| 路由规则 / 添加直连规则… | Route rules / Add a direct rule… |
| 有条近路 | There's a shorter road |
| 以后直连 / 保持现状 | Go direct from now on / Keep as is |
| 飞往… / 原地不动 | Switch to… / Stay put |
| 关闭时保持回家通道 | Keep the home link when off |
| 退出DragonLeap | Quit DragonLeap |

The panel also shows a four-character idiom for the moment. 一路顺风 (a fair wind all the way) means all is well. 塞翁失马 (the old man who lost his horse) means your exit is down and another might turn out better.

## Privacy

- Your traffic goes only to the exits you add. DragonLeap has no servers and collects nothing.
- It downloads three public lists: country address ranges from [ipdeny.com](https://www.ipdeny.com), network owners from [iptoasn.com](https://iptoasn.com), and your current country from [Cloudflare's trace page](https://www.cloudflare.com/cdn-cgi/trace).
- Route timings stay on your Mac, in `~/Library/Application Support/DragonLeap/`.
- Updates: every six hours the app reads a small signed file from this repo's latest GitHub release to see if there's a newer version. Nothing about you or your traffic is sent.

## Use it lawfully

DragonLeap is a WireGuard client for your own servers. It provides no servers and no service. You are responsible for following the laws where you are and the rules of the networks you use.

## Updates

The app updates itself. It downloads a new version in the background, checks its signature, and swaps it in only when the tunnel is quiet and you're at the Mac. You get a notification afterwards, and your exit stays as it was. Right-click the 龙 › 检查更新 to check now, or run `dragonctl update`. `dragonctl version` shows what's installed.

## A tunnel inside a tunnel

`dragonctl via home office` reaches the home exit inside the office tunnel (`on home --road office` is the older spelling). The outer tunnel lives only inside the tunnel extension, on a userspace network stack, so nothing but the inner tunnel's encrypted packets can use it. The office gateway sees WireGuard packets to home; names, destinations and data are inside. If the outer tunnel drops, traffic stops. `dragonctl via home none` goes straight again. One level only. A layer (外罩) is a different thing: a WireGuard config registered with `dragonctl layer add <name> <conf>` (Cloudflare WARP made with `wgcf` is the usual one) rides inside whichever exit and road you chose, so sites see the layer's address. None or one at a time, picked in the panel or with `dragonctl layer <name|off>`; never on a tunnel road, and never switched on by itself. Tests: `ne/scripts/test.sh`.

## Uninstall

Quit DragonLeap (right-click › 退出DragonLeap), drag it from Applications to the Trash, and remove its entries in System Settings › VPN. macOS removes the network extension along with the app.

## Build from source

You need Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and Go (`brew install xcodegen go`).

```sh
cd ne
scripts/fetch-wireguardkit.sh
xcodegen generate
xcodebuild -project DragonLeap.xcodeproj -scheme DragonLeap -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

To run it you need a signed build, because system extensions need an Apple Developer team. [ne/README.md](ne/README.md) covers signing and the helper scripts. [docs/DESIGN.md](docs/DESIGN.md) has the design and the plans: an iPhone version, one owner with many devices, and time-limited leases for agents. Tests: `python3 tests/test_engine.py`.

The pictures in this README come from the app itself: `open -g 'dragonleap://snapshot?dir=/tmp/shots&demo=1'` draws the panel to PNG files over made-up exits and numbers, which is what the public pictures use (drop `&demo=1` for your own). The diagrams are HTML in [`docs/images/src`](docs/images/src); `bash docs/images/src/render.sh` redraws them.

## DragonLeap Tailnet (new, Linux first)

Separate from the Mac app above: a private network across your own devices on a control plane you
run, built on Headscale and the Tailscale engine. DragonLeap operates no servers; you run
`dragonplane`. It is not "no servers, no account" like the app. See [tailnet/README.md](tailnet/README.md)
and the [product brief](docs/tailnet/00-product-brief.md).

## Status

A personal project that I use every day, shared as is. Version 0.4.1.

## License

MIT. DragonLeap uses [WireGuardKit and wireguard-go](https://git.zx2c4.com/wireguard-apple) (MIT). WireGuard is a registered trademark of Jason A. Donenfeld.
