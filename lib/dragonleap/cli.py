"""dragonctl status/on/off/list (engine-aware, via core) and doctor (the slow, thorough check), plus the tailnet verbs (tailnet.py)."""

import argparse
import json
import sys
import time

from . import core, probes, routes, tailnet


def human(d):
    ex = d["exit_probe"]
    out = [f"verdict: {d['verdict']}" + (f"  (failing: {d['failing_layer']})" if d["failing_layer"] else "")]
    if d["suggested_fix"]:
        out.append(f"fix:     {d['suggested_fix']}")
    net = d["network"]
    out.append(f"exit:    chosen {d['chosen_exit']}, active {d['active_exit']}")
    out.append(f"network: gateway {net['gateway']} ({net['interface']})" + (", metered" if net["metered"] else ""))
    out.append(f"dns:     {'ok' if ex['dns']['ok'] else 'FAIL'} {ex['dns'].get('ms')} ms {ex['dns'].get('error', '')}".rstrip())
    for a in ex["api"]:
        out.append(f"api:     {'ok  ' if a['ok'] else 'FAIL'} {a['url']} {a.get('http_status', a.get('error', ''))} {a['ms']} ms")
    if ex.get("upload"):
        u = ex["upload"]
        out.append(f"upload:  {'ok' if u['ok'] else 'FAIL'} {u['bytes'] // 1024} KB in {u['ms']} ms" + (f" ({u['kbps']} kbit/s)" if u.get("kbps") else f" {u.get('error', '')}"))
    pm = ex.get("pmtu") or {}
    out.append("pmtu:    " + ("ok, MTU %s" % pm.get("mtu") if pm.get("ok") else pm.get("verdict") or pm.get("skipped", "")))
    home = d["status"].get("home") or {}
    for name, s in (d["status"].get("sites") or {}).items():
        out.append(f"site:    {name} " + (f"up, handshake {s.get('handshake_age_s')}s ago" if s.get("up")
                                          else "down (not needed: on the home network)" if home.get("at_home") else "down"))
    if home:
        out.append(f"home:    stored gateway {home.get('gateway') or 'unset'}, this network {home.get('network') or 'unknown'}, "
                   f"at home: {'yes' if home.get('at_home') else 'no'}")
    for c in d["conflicts"]:
        out.append(f"warning: {c}")
    return "\n".join(out)


def pretty(x):
    return " ".join(w.upper() if len(w) <= 2 else w.capitalize() for w in x.split("-"))


def _ago(secs):
    secs = max(0, int(secs))
    if secs < 90:
        return "just now"
    if secs < 5400:
        return f"{round(secs / 60)} min ago"
    if secs < 129600:
        return f"{round(secs / 3600)} h ago"
    return f"{round(secs / 86400)} d ago"


def line(s):
    ex, act, h = s.get("exit", "none"), s.get("active", "none"), s.get("health", "unknown")
    head = "Off (direct)" if ex == "none" else pretty(ex)
    detail = s.get("detail", "")
    if ex != "none" and act != ex and h == "working":
        h, detail = "trouble", f"{pretty(ex)} is not up yet"
    via = " (app)" if s.get("engine") == "app" else ""
    sel = s.get("selection") or {}
    if sel.get("exit") not in (None, "none") and ex != "none":
        head = pretty(sel["exit"])
        r = sel.get("road", "direct")
        if r.startswith("via:"):
            head += f" inside {pretty(r[4:])}"
        elif r != "direct":
            head += f" by {r}"
        lay = sel.get("layer") or ("warp" if sel.get("warp") else "off")
        if lay != "off":
            head += f", {core.layer_label(lay)} on top"
    elif s.get("via") and ex != "none":
        head += f" via {pretty(s['via'])}"
    if s.get("endpoint_family") and ex != "none":
        head += f" over {s['endpoint_family']}"
    road = s.get("path_ms")
    slow = f" · slow road: {road} ms to the exit's front door" if road and road >= 250 else ""
    pk = []
    if s.get("mtu"):
        m = f"packets {s['mtu']} B"
        if s.get("mtu_manual"):
            m += " (pinned)"
        elif s.get("mtu_next"):
            m += f" ({s['mtu_next']} B fits; used when the tunnel is next quiet)"
        if s.get("mtu_checked_epoch"):
            m += f", checked {_ago(time.time() - s['mtu_checked_epoch'])}"
        pk.append(m)
    if s.get("loss_pct") is not None:
        pk.append(f"loss {s['loss_pct']}%" + _big(s))
    if s.get("upload_kbps") is not None:
        pk.append(f"upload {rate(s['upload_kbps'])}" + ("" if s.get("upload_ok") else " (1.5 MB didn't finish in 40 s)"))
    if s.get("download_kbps") is not None:
        pk.append(f"download {rate(s['download_kbps'])}")
    packets = (" · " + ", ".join(pk)) if pk and ex != "none" else ""
    return f"{head}{via} · {h}" + (f": {detail}" if detail else "") + slow + packets


MOODS = {"working": "🐉", "connecting": "🐲", "offline": "📡"}


def show(s):
    """line(s) for a person at a terminal leads with the panel's picture for the state (🐉 flying, 💤 off,
    🚪 trouble). Piped or captured output stays plain text, and --json never has one."""
    text = line(s)
    if not sys.stdout.isatty():
        return text
    h = s.get("health", "unknown")
    pic = "💤" if s.get("exit", "none") == "none" and h != "offline" else MOODS.get(h, "🚪")
    if " · trouble" in text:
        pic = "🚪"
    return f"{pic} {text}"


def rate(kbps):
    """550 -> "550 KB/s", 2100 -> "2.1 MB/s", 12400 -> "12 MB/s" (PacketPolicy.rate)."""
    if kbps < 1000:
        return f"{kbps} KB/s"
    mb = kbps / 1000
    return f"{mb:.1f} MB/s" if mb < 10 else f"{round(mb)} MB/s"


def _pct(v):
    return f"{v:.1f}".rstrip("0").rstrip(".") + "%"


def _big(m):
    """" (full-size packets 2.5%)" when big packets are lost more than the small pings show."""
    b = m.get("loss_big_pct")
    return f" (full-size packets {_pct(b)})" if b is not None and b >= 1 and b >= (m.get("loss_pct") or 0) + 1 else ""


def loss_curve(m):
    """One line: loss by packet size, what shape it has, and what that caps a single TCP stream at."""
    by = m.get("loss_by_size")
    if not by:
        return ""
    pts = " · ".join(f"{k} B {_pct(v)}" for k, v in sorted(by.items(), key=lambda kv: int(kv[0])))
    shape = {"none": "no loss", "flat": "about the same at every size", "grows": "grows with packet size"}.get(m.get("loss_shape"), "")
    cap = f"; one TCP stream tops out near {rate(m['stream_ceiling_kbps'])}" if m.get("stream_ceiling_kbps") else ""
    return f"loss by size: {pts}" + (f" ({shape})" if shape else "") + cap


def _numbers(m):
    out = ""
    if m.get("loss_pct") is not None:
        out += f", loss {m['loss_pct']}%" + _big(m)
    if m.get("upload_kbps") is not None:
        out += f", up {rate(m['upload_kbps'])}"
    if m.get("download_kbps") is not None:
        out += f", down {rate(m['download_kbps'])}"
    return out


def layers_table(s):
    """One line per layer: the one on (*), off, and each layer's numbers on top of the current exit and road."""
    sel = s.get("selection") or {}
    cur = sel.get("layer") or ("warp" if sel.get("warp") else "off")
    out = [f" {'*' if cur == 'off' else ' '} {'off':18} no layer: sites see the exit's address"]
    for m in s.get("layers") or []:
        on = "*" if m["name"] == cur else " "
        ms = (f"{m['ms']} ms" + ("" if m.get("end_to_end") else " to its front door")) if m.get("ms") is not None else "not measured"
        why = f"  (unavailable: {m['blocked']})" if m.get("blocked") else ""
        out.append(f" {on} {m['name']:18} {m.get('label', m['name']):14} {ms}{_numbers(m)}{why}")
    return "\n".join(out)


def roads_table(s):
    """One line per exit and road, with what was last measured."""
    sel = s.get("selection") or {}
    q = s.get("road_quality") or {}
    out = []
    for ex, rs in sorted((s.get("roads") or {}).items()):
        out.append(pretty(ex))
        for r in rs:
            m = q.get(ex, {}).get(r, {})
            on = "*" if sel.get("exit") == ex and sel.get("road") == r else " "
            kind = "straight" if r == "direct" else (f"inside {pretty(r[4:])}" if r.startswith("via:") else "relay")
            ms = f"{m['ms']} ms" + ("" if m.get("end_to_end") else " to first hop") if m.get("ms") is not None else "not measured"
            why = f"  (unavailable: {m['blocked']})" if m.get("blocked") else ""
            out.append(f" {on} {r:18} {kind:22} {ms}{_numbers(m)}{why}")
            if loss_curve(m):
                out.append(f"     {loss_curve(m)}")
    return "\n".join(out) or "no exits"


def resolve_exit(x, names):
    if x in names or x == "none":
        return x
    for n in names:
        if n.split("-", 1)[-1] == x:
            return n
    return x


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if "--device" in argv:   # the same verbs against another device, through the control plane
        i = argv.index("--device")
        if i + 1 >= len(argv):
            print("usage: dragonctl --device NAME status|up|down|mode split|full|on-demand ...", file=sys.stderr)
            sys.exit(2)
        from . import device
        return device.main(argv[i + 1], argv[:i] + argv[i + 2:])
    if argv[:1] == ["devices"]:
        from . import device
        return device.devices("--json" in argv)
    ap = argparse.ArgumentParser(prog="dragonctl")
    sub = ap.add_subparsers(dest="cmd", required=True)
    tp = tailnet.common_parser()
    p = sub.add_parser("doctor", parents=[tp]); p.add_argument("--json", action="store_true"); p.add_argument("--deep", action="store_true")
    p = sub.add_parser("status", parents=[tp]); p.add_argument("--json", action="store_true")
    p = sub.add_parser("on"); p.add_argument("exit")
    p.add_argument("--road", help="direct, a relay (oracle), or another exit to carry this one (office)")
    p.add_argument("--layer", help="a layer on top (warp, or one added with layer add), or off")
    p.add_argument("--warp", choices=["on", "off"], help="older form of --layer warp|off")
    p = sub.add_parser("road"); p.add_argument("road", nargs="?")
    p = sub.add_parser("roads"); p.add_argument("--json", action="store_true")
    p = sub.add_parser("relay"); p.add_argument("op", choices=["add"]); p.add_argument("name"); p.add_argument("endpoint", help="host:port")
    p.add_argument("--for", dest="exit", required=True, help="the exit this relay forwards to")
    p = sub.add_parser("warp"); p.add_argument("state", nargs="?", choices=["on", "off"])
    p = sub.add_parser("layer"); p.add_argument("args", nargs="*", help="<name>|off, or add <name> <WireGuard conf>")
    p = sub.add_parser("layers"); p.add_argument("--json", action="store_true")
    sub.add_parser("off")
    sub.add_parser("list")
    p = sub.add_parser("add"); p.add_argument("name"); p.add_argument("conf")
    p = sub.add_parser("remove"); p.add_argument("name")
    p = sub.add_parser("via"); p.add_argument("exit", nargs="?"); p.add_argument("through", nargs="?")
    p = sub.add_parser("rule"); p.add_argument("op", choices=["add", "rm"]); p.add_argument("what")
    p.add_argument("--why"); p.add_argument("--by", default="agent")
    p = sub.add_parser("propose"); p.add_argument("what"); p.add_argument("--why", required=True)
    p.add_argument("--by", default="agent"); p.add_argument("--here", action="store_true")
    p = sub.add_parser("answer"); p.add_argument("id"); p.add_argument("verdict", choices=["yes", "no"])
    sub.add_parser("sample")
    p = sub.add_parser("mark"); p.add_argument("exit"); p.add_argument("glyph", nargs="?", default="auto", help="one emoji or character, or auto")
    p = sub.add_parser("endpoint6"); p.add_argument("exit"); p.add_argument("endpoint", help="host:port, or off")
    tailnet.add_parsers(sub, tp)   # netmap, ping, up, down, logout, exit, routes, pair, device, acl, ...
    a = ap.parse_args(argv)
    if a.cmd == "doctor":
        rc = tailnet.cmd_doctor(a, probes.diagnose(deep=a.deep) if tailnet.classic_available() else None, human)
        sys.exit(rc) if rc else None
    elif a.cmd == "status":
        rc = tailnet.cmd_status(a, core.status() if tailnet.classic_available() else None, show)
        sys.exit(rc) if rc else None
    elif a.cmd in tailnet.VERBS and not (a.cmd == "routes" and a.sub is None):
        rc = tailnet.run(a)
        sys.exit(rc) if rc else None
    elif a.cmd == "on":
        names = core.exits()
        x = resolve_exit(a.exit, names)
        try:
            if a.warp is not None and a.layer is None:
                a.layer = "warp" if a.warp == "on" else "off"
            if core.roads() and (x in core.roads() or a.road or a.layer):
                out = core.select(x, a.road, layer=a.layer)
            else:
                out = core.set_exit(x)   # a relay copy or a layer by its own name, or an older app
        except ValueError as e:
            print(f"error: {e}")
            sys.exit(1)
        print(show(out))
    elif a.cmd in ("road", "warp"):
        sel = core.selection()
        if (a.road if a.cmd == "road" else a.state) is None:
            if a.cmd == "road":
                ex = sel.get("exit", "none")
                print(f"{ex}: {sel.get('road', 'direct')} (roads: {' '.join(core.roads().get(ex, ['direct']))})")
            else:
                lay = sel.get("layer", "off")
                print(f"{core.layer_label(lay)} on" + (f", inside {sel.get('exit')}" if sel.get("exit") not in (None, "none") else "") if lay != "off" else "layer off")
            return
        try:
            out = core.select(road=a.road) if a.cmd == "road" else core.select(layer="warp" if a.state == "on" else "off")
        except ValueError as e:
            print(f"error: {e}")
            sys.exit(1)
        print(show(out))
    elif a.cmd == "layer":
        try:
            if not a.args:
                sel = core.selection()
                lay = sel.get("layer", "off")
                names = [m["name"] for m in core.layers()]
                print((f"{lay} ({core.layer_label(lay)})" if lay != "off" else "off") + f" (layers: {' '.join(names) or 'none'})")
                return
            if a.args[0] == "add":
                if len(a.args) != 3:
                    ap.error("usage: dragonctl layer add <name> <WireGuard conf>")
                print(f"added layer {core.add_layer(a.args[1], a.args[2])} (off until you pick it)")
                return
            if len(a.args) != 1:
                ap.error("usage: dragonctl layer [<name>|off] | layer add <name> <conf>")
            out = core.select(layer=a.args[0])
        except ValueError as e:
            print(f"error: {e}")
            sys.exit(1)
        print(show(out))
    elif a.cmd == "layers":
        s = core.status()
        if "layers" not in s:
            s["layers"] = core.layers()
        print(json.dumps({"selection": s.get("selection"), "layers": s["layers"]}, ensure_ascii=False, indent=1) if a.json else layers_table(s))
    elif a.cmd == "roads":
        s = core.roads_report()
        print(json.dumps(s, ensure_ascii=False, indent=1) if a.json else roads_table(s))
    elif a.cmd == "relay":
        try:
            print(core.add_relay(a.name, a.endpoint, resolve_exit(a.exit, core.exits())))
        except ValueError as e:
            print(f"error: {e}")
            sys.exit(1)
    elif a.cmd in ("add", "remove"):
        try:
            core.add(a.name, a.conf) if a.cmd == "add" else core.remove(a.name)
        except ValueError as e:
            print(f"error: {e}")
            sys.exit(1)
        print(f"{'added' if a.cmd == 'add' else 'removed'} {a.name}")
    elif a.cmd == "via":
        if a.exit and not a.through:
            ap.error("usage: dragonctl via [<exit> <through|none>]")
        try:
            names = core.exits()
            got = core.set_via(resolve_exit(a.exit, names), resolve_exit(a.through, names)) if a.exit else core.vias()
        except ValueError as e:
            print(f"error: {e}")
            sys.exit(1)
        print("\n".join(f"{k} goes through {v}" for k, v in sorted(got.items())) or "every exit goes straight")
    elif a.cmd == "mark":
        print(routes._send("mark", exit=resolve_exit(a.exit, core.exits()), glyph="" if a.glyph == "auto" else a.glyph))
    elif a.cmd == "endpoint6":
        ep = "" if a.endpoint == "off" else a.endpoint
        print(routes._send("endpoint6", exit=resolve_exit(a.exit, core.exits()), endpoint=ep))
    elif a.cmd == "off":
        print(show(core.set_exit("none")))
    elif a.cmd == "routes":   # no subverb: the Classic report
        r = routes.report()
        if a.json:
            print(json.dumps(r, ensure_ascii=False, indent=1))
        else:
            print(f"network: {r['network'] or 'unknown'}")
            for x in r["rules"]:
                print(f"rule:     direct {x['kind']}:{x['value']}  {x['name']}" + (f"  ({x['why']})" if x.get("why") else "") + (f"  by {x['by']}" if x.get("by") else ""))
            for x in r["proposals"]:
                print(f"proposal: {x['id']}  {x['rule']['name']}  {x['why']}  by {x['by']}")
            for x in r["here"]:
                print(f"seen:     AS{x['asn']} {x['name'][:32]:32} {x['country']}  direct {x.get('direct_ms', '-')} ms  exit {x.get('exit_ms', '-')} ms  ({x['samples']} samples)")
    elif a.cmd in ("rule", "propose"):
        if a.cmd == "propose":
            out = routes.propose(a.what, a.why, a.by, a.here)
        else:
            out = routes.add(a.what, a.by, a.why) if a.op == "add" else routes.remove(a.what)
        print(out)
        if out.startswith("error"):
            sys.exit(1)
    elif a.cmd == "answer":
        print(routes.answer(a.id, a.verdict == "yes"))
    elif a.cmd == "sample":
        print(routes.sample())
    elif a.cmd == "list":
        app = core.app_exits()
        for n in core.exits():
            print(n + ("  (app)" if n in app else ""))


if __name__ == "__main__":
    main()
