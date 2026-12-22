"""Tests that need no network changes. Run: python3 tests/test_engine.py"""

import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "lib"))

from dragonleap import cli, core, probes  # noqa: E402


def test_verdict_layers():
    base = {"dns": {"ok": True}, "tls_ok": True, "api": [{"ok": True, "ms": 100, "url": "u"}], "pmtu": {"ok": True}}
    assert probes.verdict(base) == ("working", None)
    assert probes.verdict(dict(base, dns={"ok": False, "error": "x"}, tls_ok=False))[1] == "dns"
    assert probes.verdict(dict(base, dns={"ok": False, "error": "x"}, tls_ok=False, ip_tls={"ok": True}))[1] == "local-dns"
    assert probes.verdict(dict(base, tls_ok=False))[1] == "tls"
    assert probes.verdict(dict(base, upload={"ok": False, "bytes": 65536, "error": "reset"}))[1] == "upload"
    assert probes.verdict(dict(base, pmtu={"ok": False, "verdict": "big packets"}))[1] == "pmtu"


def test_doctor_reports_home_detection():
    d = {"verdict": "working", "failing_layer": None, "suggested_fix": None, "chosen_exit": "none", "active_exit": "none",
         "network": {"gateway": "192.0.2.1", "interface": "en0", "metered": False}, "conflicts": [],
         "exit_probe": {"dns": {"ok": True, "ms": 1}, "api": [], "pmtu": {"skipped": "no exit"}},
         "status": {"sites": {"home-link": {"up": False}},
                    "home": {"gateway": "aa:bb:cc:dd:ee:ff", "network": "aa:bb:cc:dd:ee:ff", "at_home": True}}}
    text = cli.human(d)
    assert "site:    home-link down (not needed: on the home network)" in text
    assert "home:    stored gateway aa:bb:cc:dd:ee:ff, this network aa:bb:cc:dd:ee:ff, at home: yes" in text
    d["status"]["home"] = {"gateway": None, "network": None, "at_home": False}
    assert "stored gateway unset, this network unknown, at home: no" in cli.human(d)


def test_status_passes_the_home_report_through():
    assert core.combine({}, {"home-link": "Disconnected"}, {"home": {"at_home": True}})["home"] == {"at_home": True}


def test_suggest_fix_prefers_conflicts():
    fix = probes.suggest_fix("dns", {}, "de-home", ["Tailscale is running. ..."])
    assert fix.startswith("Tailscale")


def test_domain_rule_that_matches_nothing_is_refused():
    from dragonleap import routes
    real, sent = (routes._addresses, routes._send), []
    routes._send = lambda host, **q: sent.append(q) or "ok domain:x"
    try:
        routes._addresses = lambda name: []
        assert routes.add("maas.example.com").startswith("error") and not sent
        assert routes.propose("maas.example.com", "why").startswith("error") and not sent
        routes._addresses = lambda name: ["192.0.2.1"]
        assert "not other subdomains" in routes.add("example.com")
        routes._addresses = lambda name: None   # lookup failed: let it through, say so
        assert "could not look up" in routes.add("example.com")
        assert routes.add("192.0.2.0/24") == "ok domain:x" and len(sent) == 3
    finally:
        routes._addresses, routes._send = real


def test_scripts_parse():
    for f in ("bin/dragonctl",):
        assert subprocess.run(["bash", "-n", str(ROOT / f)]).returncode == 0, f


def test_mcp_tools():
    env = dict(os.environ, PYTHONPATH=str(ROOT / "lib"))
    reqs = [{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "status", "arguments": {}}}]
    r = subprocess.run([sys.executable, "-m", "dragonleap.mcp"], input="\n".join(map(json.dumps, reqs)) + "\n",
                       env=env, capture_output=True, text=True, timeout=30)
    resp = [json.loads(l) for l in r.stdout.splitlines()]
    assert [x["id"] for x in resp] == [1, 2, 3]
    assert {t["name"] for t in resp[1]["result"]["tools"]} >= {"status", "doctor", "on", "road", "roads", "layer", "layers", "relay_add", "warp", "off", "routes", "route_rule", "route_propose"}   # tailnet tools: test_tailnet.py
    assert "health" in resp[2]["result"]["content"][0]["text"]


def test_status_line_shows_packets():
    from dragonleap import cli
    s = {"exit": "de-home", "active": "de-home", "health": "working", "engine": "app",
         "mtu": 1420, "loss_pct": 25, "upload_kbps": 13, "upload_ok": False}
    assert "packets 1420 B, loss 25%, upload 13 KB/s (1.5 MB didn't finish in 40 s)" in cli.line(s)
    assert "packets" not in cli.line({"exit": "none", "active": "none", "health": "working", "mtu": 1420})


def test_status_line_says_which_ip_family_reaches_the_exit():
    from dragonleap import cli
    s = {"exit": "de-home", "active": "de-home", "health": "working", "engine": "app", "endpoint_family": "IPv6"}
    assert cli.line(s).startswith("DE Home over IPv6 (app)")
    assert "over" not in cli.line({"exit": "de-home", "active": "de-home", "health": "working"})


def test_status_line_says_when_packets_were_checked_and_what_fits():
    import time
    from dragonleap import cli
    s = {"exit": "de-home", "active": "de-home", "health": "working", "engine": "app",
         "mtu": 1280, "mtu_next": 1420, "mtu_checked_epoch": int(time.time()) - 600}
    out = cli.line(s)
    assert "packets 1280 B (1420 B fits; used when the tunnel is next quiet), checked 10 min ago" in out
    assert "(pinned)" in cli.line({**s, "mtu_manual": True})


NC = """Available network connection services in the current set (*=enabled):
* (Connected)      36E9 VPN (com.seahyc.dragonleap) "de-home"      [VPN:com.seahyc.dragonleap]
* (Disconnected)   36EA VPN (com.seahyc.dragonleap) "de-office"    [VPN:com.seahyc.dragonleap]
* (Connected)      A736 VPN (io.tailscale.ipn.macsys) "Tailscale"  [VPN:io.tailscale.ipn.macsys]
"""


def test_parse_nc_list_only_the_app():
    assert core.parse_nc_list(NC) == {"de-home": "Connected", "de-office": "Disconnected"}


def test_status_shows_the_app_exit():
    s = core.combine(core.parse_nc_list(NC))
    assert (s["engine"], s["exit"], s["active"], s["health"]) == ("app", "de-home", "de-home", "working")
    assert cli.line(s) == "DE Home (app) · working"


def test_status_says_what_the_exit_goes_through():
    s = core.combine({"de-home": "Connected"}, {}, {"vias": {"de-home": "de-office"}})
    assert cli.line(s) == "DE Home via DE Office (app) · working", cli.line(s)
    off = core.combine({"de-home": "Disconnected"}, {}, {"vias": {"de-home": "de-office"}})
    assert cli.line(off) == "Off (direct) · working"


def test_via_refuses_unknown_exits_before_asking_the_app():
    real = core.app_exits
    core.app_exits = lambda: {"de-home": "Disconnected"}
    try:
        core.set_via("de-home", "nope")
        raise AssertionError("accepted an unknown exit")
    except ValueError as e:
        assert "unknown exit: nope" in str(e)
    finally:
        core.app_exits = real


def test_home_link_is_not_an_exit():
    configs = {"de-home": "Disconnected", "de-office": "Disconnected", "home-lan": "Connected"}
    exits, sites = core.split_roles(configs, {"site": "home-lan"})
    assert "home-lan" not in exits and sites == {"home-lan": "Connected"}
    s = core.combine(exits, sites, {})
    assert s["exit"] == "none" and s["sites"]["home-lan"]["up"] is True
    assert cli.line(s) == "Off (direct) · working"


def test_off_with_the_app_home_link():
    exits, sites = core.split_roles({"de-home": "Disconnected", "home-link": "Connected"}, {"site": "home-link"})
    s = core.combine(exits, sites, {})
    assert (s["engine"], s["health"], s["detail"]) == ("none", "working", "")
    assert s["sites"] == {"home-link": {"up": True}}
    assert cli.line(s) == "Off (direct) · working"


def test_short_exit_names():
    assert cli.resolve_exit("home", ["de-home", "de-office"]) == "de-home"
    assert cli.resolve_exit("none", ["de-home"]) == "none"

def test_status_line_shows_exit_road_and_warp():
    info = {"selection": {"exit": "de-home", "road": "oracle", "warp": True}, "vias": {"warp": "de-home-oracle"}}
    s = core.combine({"warp": "Connected"}, {}, info)
    assert cli.line(s) == "DE Home by oracle, WARP on top (app) · working", cli.line(s)
    s = core.combine({"de-office": "Connected"}, {}, {"selection": {"exit": "de-office", "road": "direct", "warp": False}})
    assert cli.line(s) == "DE Office (app) · working", cli.line(s)


def test_select_refuses_unknown_exits_and_roads_before_asking_the_app():
    sent = []
    run, status = core._run, core.app_status
    core._run = lambda cmd, timeout=10: sent.append(cmd) or (0, "")
    core.app_status = lambda: {"roads": {"de-home": ["direct", "oracle"], "de-office": ["direct"]},
                               "selection": {"exit": "de-office", "road": "direct", "warp": False}}
    try:
        for kw in ({"exit": "de-nowhere"}, {"road": "oracle"}, {"exit": "de-office", "road": "oracle"}):
            try:
                core.select(**kw)
                raise AssertionError(f"accepted {kw}")
            except ValueError:
                pass
    finally:
        core._run, core.app_status = run, status
    assert sent == []

def test_roads_resolve_relays_and_carrier_exits_like_the_app():
    have = {"de-home": ["direct", "oracle", "via:de-office"], "de-office": ["direct", "via:de-home"]}
    assert core.resolve_road("de-home", "office", have) == "via:de-office"
    assert core.resolve_road("de-home", "de-office", have) == "via:de-office"
    assert core.resolve_road("de-home", "oracle", have) == "oracle"
    assert core.resolve_road("de-home", "直达", have) == "direct"
    assert core.resolve_road("de-office", "home", have) == "via:de-home"
    for bad in ("oracle", "office", "nowhere"):
        try:
            core.resolve_road("de-office", bad, have)
            raise AssertionError(f"accepted {bad}")
        except ValueError:
            pass


def test_roads_table_shows_loss_by_size_and_what_a_single_stream_can_reach():
    from dragonleap import cli
    s = {"selection": {"exit": "de-home", "road": "oracle"}, "roads": {"de-home": ["oracle"]},
         "road_quality": {"de-home": {"oracle": {"ms": 225, "end_to_end": True, "loss_pct": 0, "loss_big_pct": 2.5,
                                                 "loss_by_size": {"1396": 2.5, "200": 0.0, "800": 0.7},
                                                 "loss_shape": "grows", "stream_ceiling_kbps": 46}}}}
    t = cli.roads_table(s)
    assert "loss 0% (full-size packets 2.5%)" in t, t
    assert "loss by size: 200 B 0% · 800 B 0.7% · 1396 B 2.5% (grows with packet size); one TCP stream tops out near 46 KB/s" in t, t
    quiet = {"ms": 14, "end_to_end": True, "loss_pct": 0, "loss_big_pct": 0.0}
    assert "full-size" not in cli._numbers(quiet) and cli.loss_curve(quiet) == ""


def test_roads_table_marks_the_current_road_and_why_others_cannot_be_used():
    s = {"selection": {"exit": "de-home", "road": "via:de-office", "warp": False},
         "roads": {"de-home": ["direct", "oracle", "via:de-office"]},
         "road_quality": {"de-home": {"direct": {"ms": 112, "loss_pct": 4, "end_to_end": True},
                                      "oracle": {"ms": 12, "end_to_end": False},
                                      "via:de-office": {"ms": 61, "loss_pct": 0, "end_to_end": True, "blocked": "layerOnTunnel"}}}}
    t = cli.roads_table(s)
    assert " * via:de-office" in t and "inside" in t and "61 ms, loss 0%" in t and "unavailable" in t, t
    assert "12 ms to first hop" in t and "112 ms, loss 4%" in t, t
    assert "inside" in cli.line({**s, "exit": "de-home", "active": "de-home", "health": "working"})



def test_status_line_names_the_layer_and_both_speeds():
    info = {"selection": {"exit": "de-home", "road": "oracle", "layer": "layer-mullvad", "warp": True},
            "mtu": 1396, "loss_pct": 0, "upload_kbps": 550, "upload_ok": True, "download_kbps": 2100}
    s = core.combine({"layer-mullvad": "Connected"}, {}, info)
    assert cli.line(s).startswith("DE Home by oracle, mullvad on top (app) · working"), cli.line(s)
    assert "upload 550 KB/s, download 2.1 MB/s" in cli.line(s), cli.line(s)
    assert cli.rate(999) == "999 KB/s" and cli.rate(12400) == "12 MB/s"


def test_layers_resolve_like_the_app():
    have = [{"name": "warp"}, {"name": "warp-jp"}, {"name": "layer-mullvad"}]
    assert core.resolve_layer("mullvad", have) == "layer-mullvad"
    assert core.resolve_layer("WARP", have) == "warp"
    assert core.resolve_layer("warp-jp", have) == "warp-jp"
    assert core.resolve_layer("无", have) == "off"
    try:
        core.resolve_layer("proton", have)
        raise AssertionError("accepted proton")
    except ValueError:
        pass
    assert [core.is_layer(n) for n in ("warp", "warp-jp", "layer-x", "layer-", "de-home")] == [True, True, True, False, False]


def test_layer_select_sends_layer_and_warp_alias_maps_to_it():
    sent = []
    run, status = core._run, core.app_status
    core._run = lambda cmd, timeout=10: sent.append(cmd) or (0, "")
    core.app_status = lambda: {"roads": {"de-home": ["direct", "oracle"]}, "layers": [{"name": "warp"}, {"name": "layer-mullvad"}],
                               "selection": {"exit": "de-home", "road": "oracle", "layer": "off"}}
    wait, st = core._wait, core.status
    core._wait = lambda pred, secs: True
    core.status = lambda: {}
    try:
        core.select(layer="mullvad")
        core.select(warp=True)
        core.select(warp=False)
        try:
            core.select(layer="proton")
            raise AssertionError("accepted proton")
        except ValueError:
            pass
    finally:
        core._run, core.app_status, core._wait, core.status = run, status, wait, st
    urls = [c[-1] for c in sent]
    assert urls == ["dragonleap://select?layer=layer-mullvad", "dragonleap://select?layer=warp", "dragonleap://select?layer=off"], urls


def test_layers_table_marks_the_one_on_and_blocked_ones():
    s = {"selection": {"exit": "de-home", "road": "oracle", "layer": "warp"},
         "layers": [{"name": "warp", "label": "WARP", "ms": 71, "end_to_end": True, "loss_pct": 0, "upload_kbps": 1900, "download_kbps": 5200},
                    {"name": "layer-mullvad", "label": "mullvad", "ms": 164, "end_to_end": False, "blocked": "layerOnTunnel"}]}
    t = cli.layers_table(s)
    assert "   off" in t and " * warp" in t and "71 ms, loss 0%, up 1.9 MB/s, down 5.2 MB/s" in t, t
    assert "164 ms to its front door" in t and "unavailable: layerOnTunnel" in t, t
    assert cli.line({**s, "exit": "warp", "active": "warp", "health": "working", "engine": "app"}).startswith("DE Home by oracle, WARP on top")


def test_terminal_output_leads_with_a_picture_but_pipes_stay_plain():
    on = {"exit": "de-home", "active": "de-home", "health": "working"}
    off = {"exit": "none", "active": "none", "health": "working"}
    bad = {"exit": "de-home", "active": "de-home", "health": "trouble"}
    real = cli.sys.stdout
    class Tty:
        def isatty(self): return True
    try:
        assert cli.show(on) == cli.line(on), "not a terminal: plain"
        cli.sys.stdout = Tty()
        assert cli.show(on) == "🐉 " + cli.line(on)
        assert cli.show(off).startswith("💤 Off (direct)")
        assert cli.show(bad).startswith("🚪 ")
        assert cli.show({**on, "health": "connecting"}).startswith("🐲 ")
    finally:
        cli.sys.stdout = real


def test_device_commands_talk_to_the_control_plane():
    """dragonctl --device: right requests, readable one-liners, and an honest answer when the phone is silent."""
    import threading, io, contextlib
    from http.server import BaseHTTPRequestHandler, HTTPServer
    from dragonleap import device
    seen = []
    state = {"answer": True}
    status = {"state": "up", "mode": "split", "network": "cellular", "exit": "home", "handshake_age_s": 7,
              "on_demand": {"cellular": True, "wifi": False}, "enabled": True}

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def reply(self, code, obj):
            b = json.dumps(obj).encode(); self.send_response(code); self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
        def do_GET(self):
            seen.append(("GET", self.path, self.headers.get("authorization")))
            self.reply(200, {"name": "iphone", "last_seen_s_ago": 3, "status": status})
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            seen.append(("POST", self.path, body))
            done = state["answer"]
            self.reply(200, {"id": "c_1", "state": "done" if done else "pending", "ok": True, "device_status": dict(status, mode=body["args"].get("mode", "split")), "last_seen_s_ago": 1})

    srv = HTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    old = {k: os.environ.get(k) for k in ("DRAGONLEAP_CP_URL", "DRAGONLEAP_CP_TOKEN")}
    os.environ["DRAGONLEAP_CP_URL"] = f"http://127.0.0.1:{srv.server_port}/dl"; os.environ["DRAGONLEAP_CP_TOKEN"] = "dl_abc"
    def run(*argv):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            try: device.main("iphone", list(argv)); code = 0
            except SystemExit as e: code = e.code
        return code, buf.getvalue().strip()
    try:
        code, text = run("status")
        assert code == 0 and text.startswith("iphone · tunnel up (split) on cellular via home · handshake 7 s ago · on-demand: cellular on, wifi off"), text
        assert seen[-1] == ("GET", "/dl/v1/devices/iphone", "Bearer dl_abc")
        code, text = run("mode", "full")
        assert code == 0 and "(full)" in text and seen[-1][2] == {"op": "mode", "args": {"mode": "full"}, "wait": 25}, (text, seen[-1])
        run("on-demand", "wifi", "on", "cellular", "off")
        assert seen[-1][2]["args"] == {"wifi": True, "cellular": False}
        state["answer"] = False
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            code, _ = run("down", "--wait", "1")
        assert code == 1 and "has not answered" in err.getvalue(), err.getvalue()
        assert run("mode", "sideways")[0] == 1
        parked = device.line({"name": "iphone", "last_seen_s_ago": 400, "status": {"state": "parked", "park_reason": "turned down", "network": "wifi", "enabled": False, "on_demand": {}}})
        assert "parked (turned down) on wifi" in parked and "turned down" in parked and "not answering" in parked, parked
    finally:
        srv.shutdown()
        for k, v in old.items():
            os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)

def test_device_battery_report_splits_by_power_network_and_state():
    """dragonctl --device NAME battery: each stretch of the same setting gets its own per-hour cost."""
    from dragonleap import device
    def x(t, power, net, state, polls, cpu, batt, charging="unplugged"):
        return {"t": t, "since": 1, "power": power, "network": net, "state": state, "polls": polls, "wakes": 0, "pokes": 0,
                "failures": 0, "control_bytes": polls * 1000, "tunnel_rx": 0, "tunnel_tx": 0, "cpu_s": cpu, "app_cpu_s": 0,
                "battery": batt, "charging": charging}
    h = [x(0, "baseline", "cellular", "parked", 0, 0.0, 0.90), x(3600, "baseline", "cellular", "parked", 144, 36.0, 0.86),
         x(3700, "saver", "cellular", "parked", 144, 36.0, 0.86), x(7300, "saver", "cellular", "parked", 156, 39.0, 0.85),
         x(7400, "saver", "wifi", "up", 156, 39.0, 0.85, "charging"), x(9200, "saver", "wifi", "up", 162, 40.0, 0.90, "charging")]
    rows = device.segments(h)
    assert [(r["power"], r["network"], r["tunnel"]) for r in rows] == [("baseline", "cellular", "parked"), ("saver", "cellular", "parked"), ("saver", "wifi", "carrying")], rows
    assert rows[0]["polls_per_h"] == 144 and rows[0]["cpu_s_per_h"] == 36 and rows[0]["battery_pct_per_h"] == 4, rows[0]
    assert rows[1]["polls_per_h"] == 12 and rows[1]["battery_pct_per_h"] == 1, rows[1]
    assert "battery_pct_per_h" not in rows[2], "a charging stretch says nothing about drain"
    text = device.battery_text("iphone", rows)
    assert "baseline · cellular · parked" in text and "144 check-ins/h" in text and "battery −4.0%/h" in text, text
    assert device.battery_text("iphone", []).startswith("iphone: no telemetry")
    line = device.line({"name": "iphone", "last_seen_s_ago": 5, "status": {"state": "parked", "park_reason": "offline", "network": "none",
                        "on_demand": {}, "power": "saver", "telemetry": {"battery": 0.42, "charging": "unplugged", "low_power": True}}})
    assert "battery 42% unplugged, low power mode · power saver" in line, line


if __name__ == "__main__":
    failed = 0
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            try:
                fn(); print("ok  ", name)
            except Exception as e:
                failed += 1; print("FAIL", name, repr(e))
    sys.exit(1 if failed else 0)
