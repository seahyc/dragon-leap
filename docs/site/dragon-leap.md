---
title: "龙跳墙 DragonLeap"
slug: "dragonleap"
aliases:
  - "/projects/dragon-leap/"
  - "/making/dragon-leap/"
visibility: public
description: "A Mac menu bar app that sends your internet through a WireGuard router you already own. Local sites stay local in any country, it suggests faster routes for you to approve, and AI agents get a command line to check and steer the network."
tech: ["Swift", "Network Extension", "WireGuard", "MCP"]
github: "https://github.com/seahyc/dragon-leap"
weight: -7
date: 2026-12-17
cover: "/images/making/dragonleap/hero.png"
cover_alt: "龙跳墙 DragonLeap: the panel hanging from the 龙 in the menu bar, connected home through a relay, suggesting a faster direct route"
---

I spend long stretches behind the Great Firewall, usually on hotel Wi-Fi, and my coding agents run requests that last for hours. One dropped connection throws away the whole request. So I built a menu bar app that sends my Mac's traffic home, through the router I already own, and checks that the tunnel is actually carrying traffic.

![The panel in five states: connected, one exit carried inside another (dark mode), the 外罩 layer chooser open with WARP on, a suggested shorter road, and an exit that stopped answering](/images/making/dragonleap/panels.png)

It gives the Mac two roads. Sites hosted in the country you're in, like Meituan and AMAP in China, go straight out over the local network. Everything else goes through a WireGuard tunnel to your own router. There's nothing to rent and no account to make.

![Local sites go direct, everything else goes home through WireGuard](/images/making/dragonleap/how-it-works.png)

It watches as you go. When a service answers far faster directly than through the exit, say 38 ms against 290 ms, it offers to send it direct from now on. When an exit stops answering, it names the one that worked most recently and waits. It never switches anything on its own.

![A suggestion card: 有条近路, direct 38 ms versus 290 ms through the exit](/images/making/dragonleap/proposal-light.png)

My agents use it too. `dragonctl status` tells them in one line whether the network or the API is the problem, and `dragonctl propose` lets them suggest a route that I approve with a tap. It also runs as an MCP server.

![An agent reading packet loss with dragonctl and proposing a direct route](/images/making/dragonleap/agents.png)

The menus are in Chinese, with a four-character idiom for the moment: 一路顺风 when all is well, 塞翁失马 when your exit is down and another might turn out better. The README has a glossary.

[Download for macOS](https://github.com/seahyc/dragon-leap/releases/latest) · [Source code](https://github.com/seahyc/dragon-leap)
