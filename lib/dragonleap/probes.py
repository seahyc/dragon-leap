"""Layered probes and diagnose: does the current exit actually work, and if not, which layer broke.

Layers, in order: physical (local router + its DNS), tunnel (WireGuard handshake), dns,
tls (agents' API hosts), upload (a real POST; catches packet-size black holes), pmtu.
"""

import concurrent.futures as cf
import json
import os
import re
import socket
import ssl
import subprocess
import time
import urllib.request

from . import core


def _ms(t0):
    return round((time.monotonic() - t0) * 1000)


def _run(cmd, timeout=10):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired:
        return 124, "timeout"
    except OSError as e:
        return 127, str(e)


def probe_dns(host, timeout=5):
    t0 = time.monotonic()
    with cf.ThreadPoolExecutor(1) as ex:
        fut = ex.submit(socket.getaddrinfo, host, 443, socket.AF_INET, socket.SOCK_STREAM)
        try:
            addrs = sorted({a[4][0] for a in fut.result(timeout=timeout)})
            return {"ok": True, "ms": _ms(t0), "host": host, "addresses": addrs[:4]}
        except cf.TimeoutError:
            return {"ok": False, "ms": _ms(t0), "host": host, "error": "timeout"}
        except OSError as e:
            return {"ok": False, "ms": _ms(t0), "host": host, "error": str(e)[:120]}


def probe_https(url, timeout=10):
    """Any HTTP answer proves DNS, TCP and TLS work through this path."""
    t0 = time.monotonic()
    req = urllib.request.Request(url, method="HEAD", headers={"User-Agent": "dragon-leap-probe/1"})
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ssl.create_default_context()) as r:
            code = r.status
    except urllib.error.HTTPError as e:
        code = e.code
    except (urllib.error.URLError, OSError, ssl.SSLError) as e:
        reason = getattr(e, "reason", e)
        return {"ok": False, "url": url, "ms": _ms(t0), "error": str(reason)[:160]}
    return {"ok": True, "url": url, "ms": _ms(t0), "http_status": code}


def probe_upload(url, nbytes, timeout=30):
    t0 = time.monotonic()
    data = os.urandom(nbytes)
    req = urllib.request.Request(url, data=data, method="POST",
                                 headers={"Content-Type": "application/octet-stream",
                                          "User-Agent": "dragon-leap-probe/1"})
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=ssl.create_default_context()) as r:
            r.read(4096)
            code = r.status
    except urllib.error.HTTPError as e:
        code = e.code
    except (urllib.error.URLError, OSError, ssl.SSLError) as e:
        return {"ok": False, "bytes": nbytes, "ms": _ms(t0), "error": str(getattr(e, "reason", e))[:160]}
    ms = max(_ms(t0), 1)
    return {"ok": 200 <= code < 300, "bytes": nbytes, "ms": ms, "http_status": code,
            "kbps": round(nbytes * 8 / ms, 1)}


def ping(host, size, timeout_s=2):
    rc, _ = _run(["ping", "-c", "1", "-t", str(timeout_s), "-D", "-s", str(size), host], timeout=timeout_s + 2)
    return rc == 0


def interface_for(host):
    rc, out = _run(["route", "-n", "get", host], timeout=5)
    m = re.search(r"interface: (\S+)", out)
    return m.group(1) if m else None


def interface_mtu(ifc):
    rc, out = _run(["ifconfig", ifc], timeout=5)
    m = re.search(r"mtu (\d+)", out)
    return int(m.group(1)) if m else None


def probe_pmtu(host):
    """Largest don't-fragment ping that crosses the tunnel. Packets bigger than the outer path
    allows vanish silently (incident 2), so a full-size ping failing while small ones pass means
    the tunnel MTU must come down."""
    if not host:
        return {"ok": None, "skipped": "no ping target for this exit"}
    ifc = interface_for(host)
    mtu = interface_mtu(ifc) if ifc else None
    if not mtu:
        return {"ok": None, "skipped": "no route to ping target"}
    if not ping(host, 56):
        return {"ok": None, "skipped": f"{host} does not answer ping", "interface": ifc}
    full = mtu - 28
    # The link may be lossy: only call it a black hole when full-size pings keep failing
    # while small ones keep passing.
    if any(ping(host, full) for _ in range(3)) or not ping(host, 56):
        return {"ok": True, "interface": ifc, "mtu": mtu, "largest_payload": full}
    lo, hi = 548, full - 1
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if ping(host, mid) or ping(host, mid):
            lo = mid
        else:
            hi = mid - 1
    suggested = (lo + 28) // 8 * 8
    return {"ok": False, "interface": ifc, "mtu": mtu, "largest_payload": lo,
            "suggested_mtu": max(1200, min(suggested, mtu - 8)) if suggested >= 1200 else 1200,
            "verdict": f"packets over {lo + 28} bytes are dropped; MTU {mtu} is too large"}


def probe_physical(fp):
    gw = fp.get("gateway")
    if not gw:
        return {"ok": False, "error": "no physical default route (Wi-Fi off or not joined)"}
    t0 = time.monotonic()
    up = ping(gw, 56, 2)
    return {"ok": up, "gateway": gw, "interface": fp.get("interface"), "ms": _ms(t0) if up else None,
            **({} if up else {"error": "local router does not answer"})}


def foreign_tunnels():
    """Other VPN stacks that could fight ours (incident 1, 9)."""
    found = []
    rc, out = _run(["scutil", "--nc", "list"], timeout=5)
    for line in out.splitlines():
        if "(Connected)" in line or "(Connecting)" in line:
            m = re.search(r'"([^"]+)"', line)
            found.append({"kind": "system-vpn", "name": m.group(1) if m else line.strip()[:60],
                          "wireguard_app": "com.wireguard.macos" in line})
    rc, out = _run(["tailscale", "status", "--json"], timeout=8)
    ts = None
    if rc == 0:
        try:
            d = json.loads(out)
            exit_node = next((p.get("HostName") for p in (d.get("Peer") or {}).values() if p.get("ExitNode")), None)
            ts = {"state": d.get("BackendState"), "exit_node": exit_node,
                  "health": (d.get("Health") or [])[:3]}
        except ValueError:
            pass
    return found, ts


PROBE = {
    "dns_host": "api.anthropic.com",
    "api_hosts": ["https://api.anthropic.com/", "https://api.openai.com/", "https://chatgpt.com/"],
    "upload_url": "https://speed.cloudflare.com/__up",
    "upload_bytes": 65536, "metered_upload_bytes": 16384, "deep_upload_bytes": 1500000,
    "ping": "1.1.1.1",
}


def probe_exit(exit_name, *, upload=True, deep=False, metered=False):
    p = PROBE
    res = {"exit": exit_name, "at": time.strftime("%Y-%m-%dT%H:%M:%S%z")}
    res["dns"] = probe_dns(p["dns_host"])
    with cf.ThreadPoolExecutor(4) as ex:
        res["api"] = list(ex.map(probe_https, p["api_hosts"]))
    res["tls_ok"] = any(a["ok"] for a in res["api"])
    # No DNS needed: if this answers while names fail, the path works and DNS is the problem.
    res["ip_tls"] = probe_https("https://1.1.1.1/cdn-cgi/trace", timeout=8) if not (res["dns"]["ok"] and res["tls_ok"]) else {"ok": True, "skipped": "not needed"}
    if upload:
        n = p["deep_upload_bytes"] if deep and not metered else (p["metered_upload_bytes"] if metered else p["upload_bytes"])
        res["upload"] = probe_upload(p["upload_url"], n, timeout=60 if deep else 30)
    res["pmtu"] = probe_pmtu(p["ping"]) if exit_name not in ("none", None) else {"ok": None, "skipped": "no exit"}
    res["verdict"], res["layer"] = verdict(res)
    res["ok"] = res["layer"] is None
    return res


def verdict(res):
    if not res["dns"]["ok"] and not res["tls_ok"]:
        if (res.get("ip_tls") or {}).get("ok"):
            return "DNS is broken on this Mac (the path itself works: 1.1.1.1 answers)", "local-dns"
        return "nothing gets through this exit (DNS and TLS both fail)", "dns"
    if not res["dns"]["ok"]:
        return f"DNS fails ({res['dns'].get('error')}) but HTTPS works: resolver problem", "dns"
    if not res["tls_ok"]:
        return "DNS works but no API host answers over TLS", "tls"
    up = res.get("upload")
    if up and not up["ok"]:
        return f"small requests work but a {up['bytes'] // 1024} KB upload fails ({up.get('error', up.get('http_status'))})", "upload"
    pm = res.get("pmtu") or {}
    if pm.get("ok") is False:
        return pm["verdict"], "pmtu"
    slow = [a for a in res["api"] if a["ok"] and a["ms"] > 3000]
    if slow:
        return "working, but slow: " + ", ".join(f"{a['url']} {a['ms']} ms" for a in slow), None
    return "working", None


def diagnose(deep=False):
    st = core.status()
    net = core.network()
    fp = {"gateway": net["gateway"], "interface": net["interface"]}
    phys = probe_physical(fp)
    foreign, ts = foreign_tunnels()
    active = st.get("active", "none")
    ex = probe_exit(active, upload=True, deep=deep, metered=net["metered"])
    conflicts = []
    if any(f.get("wireguard_app") for f in foreign) and active != "none":
        conflicts.append("the WireGuard app has a tunnel up alongside Dragon Leap's: two tunnels fight over routes and DNS. Quit the WireGuard app.")
    if ts and ts.get("state") == "Running":
        conflicts.append("Tailscale is running. On networks that block its servers it breaks traffic for the whole Mac. Turn it off there.")
    res_dns = resolvers()
    if res_dns and res_dns[0] == "100.100.100.100":
        conflicts.append("Tailscale is this Mac's DNS resolver; run: tailscale set --accept-dns=false")
    layer = None if phys["ok"] else "physical"
    verdict_text = ex["verdict"] if phys["ok"] else phys["error"]
    if phys["ok"]:
        layer = ex["layer"]
    if conflicts and layer:
        verdict_text += " (likely cause: " + conflicts[0].split(":")[0].split(".")[0] + ")"
    return {
        "at": ex["at"], "verdict": verdict_text, "failing_layer": layer,
        "suggested_fix": suggest_fix(layer, ex, active, conflicts),
        "chosen_exit": st.get("exit"), "active_exit": active, "status": st,
        "network": net, "physical": phys, "exit_probe": ex,
        "foreign_tunnels": foreign, "tailscale": ts, "conflicts": conflicts,
    }


def resolvers():
    """System resolvers in order (first is the default)."""
    rc, out = _run(["scutil", "--dns"], timeout=5)
    m = re.search(r"DNS configuration\n\nresolver #1\n(.*?)\n\n", out, re.S)
    return re.findall(r"nameserver\[\d+\] : (\S+)", m.group(1)) if m else []


def suggest_fix(layer, ex, active, conflicts):
    if layer is None:
        return None
    if conflicts:
        return conflicts[0]
    if layer == "physical":
        return "check Wi-Fi: rejoin the network, or open the captive portal page if this is a hotel"
    if layer == "pmtu":
        return f"big packets fail: set MTU = {ex['pmtu'].get('suggested_mtu')} in the file of {active} and add it again (dragonctl add)"
    if layer == "local-dns":
        return "DNS is broken on this Mac: check `scutil --dns` and other VPNs"
    if layer == "upload":
        return f"large requests fail: try MTU = 1200 in the file of {active} (dragonctl add), or the other exit"
    return "try the other exit (dragonctl on office / on home) or dragonctl off"
