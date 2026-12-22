"""Dragon Leap core (user side): status, the exit commands, network fingerprint. Stdlib only.

The app (Network Extension, /Applications/DragonLeap.app) carries every tunnel; this module drives it
through dragonleap:// URLs and reads what it reports. It never changes routes or DNS itself.
"""

import json
import os
import re
import subprocess
import time
from pathlib import Path
from urllib.parse import urlencode

METERED_GATEWAYS = ("172.20.10.1", "192.168.43.1")  # iPhone / Android hotspots


def _run(cmd, timeout=10):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout + p.stderr
    except subprocess.TimeoutExpired:
        return 124, "timeout"
    except OSError as e:
        return 127, str(e)


APP_BUNDLE = "com.seahyc.dragonleap"
_NC_LINE = re.compile(r'\((?P<state>[^)]+)\)\s+\S+\s+VPN\s+\((?P<bundle>[^)]+)\)\s+"(?P<name>[^"]+)"')


def parse_nc_list(text):
    """`scutil --nc list` -> {exit name: state} for the app's configurations."""
    out = {}
    for line in text.splitlines():
        m = _NC_LINE.search(line)
        if m and m["bundle"] == APP_BUNDLE:
            out[m["name"]] = m["state"]
    return out


HOME = Path(os.path.expanduser("~"))   # Path.home() raises for a service account with no home directory
APP_STATUS = HOME / "Library/Application Support/DragonLeap/app-status.json"


def app_status():
    try:
        return json.loads(APP_STATUS.read_text())
    except (OSError, ValueError):
        return {}


def app_configs():
    """Every app configuration -> state, exits and the home link alike."""
    rc, out = _run(["scutil", "--nc", "list"], timeout=5)
    return parse_nc_list(out) if rc == 0 else {}


def split_roles(configs, app):
    """(exits, sites): the app's status names its home link; anything else is an exit."""
    site = app.get("site")
    exits = {n: st for n, st in configs.items() if n != site}
    sites = {n: st for n, st in configs.items() if n == site}
    return exits, sites


def app_exits():
    return split_roles(app_configs(), app_status())[0]


def combine(app, sites=None, app_info=None):
    """One status from the app's configurations and what it last reported."""
    sites, app_info = sites or {}, app_info or {}
    site_state = {n: {"up": st == "Connected"} for n, st in sites.items()}
    live = {n: st for n, st in app.items() if st in ("Connected", "Connecting", "Reasserting")}
    if not live:
        return {"engine": "none", "exit": "none", "active": "none", "health": "working", "detail": "",
                "sites": site_state, **({"home": app_info["home"]} if "home" in app_info else {})}
    name, st = next(iter(live.items()))
    return {"engine": "app", "exit": name, "active": name if st == "Connected" else "none",
            "health": "working" if st == "Connected" else "connecting",
            "detail": "" if st == "Connected" else f"{name}: {st.lower()}",
            "latency_ms": app_info.get("latency_ms"),
            "via": (app_info.get("vias") or {}).get(name),
            **{k: app_info[k] for k in ("selection", "roads", "road_quality", "layers") if k in app_info},
            "path_ms": (app_info.get("path_ms") or {}).get(name),
            **{k: app_info[k] for k in ("mtu", "mtu_manual", "mtu_checked_epoch", "mtu_next", "loss_pct", "upload_kbps", "upload_ok", "download_kbps", "loss_big_pct", "loss_by_size") if k in app_info},
            "sites": site_state, "updated_epoch": app_info.get("updated_epoch", 0),
            **({"home": app_info["home"]} if "home" in app_info else {})}


def status():
    info = app_status()
    exits_, sites = split_roles(app_configs(), info)
    return combine(exits_, sites, info)


def exits():
    return sorted(app_exits())


def _wait(pred, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.25)
    return pred()


def _app_choose(name):
    _run(["open", "-g", f"dragonleap://choose?exit={name}"], timeout=10)


def vias():
    """{exit: the exit it goes through}."""
    return app_status().get("vias") or {}


def _known(*names):
    have = app_exits()
    for n in names:
        if n not in have:
            raise ValueError(f"unknown exit: {n} (have: {' '.join(sorted(have)) or 'none'})")


def set_via(name, through):
    """Send `name` inside `through` ("none" clears it). The running exit reconnects."""
    _known(*([name] if through == "none" else [name, through]))
    want = None if through == "none" else through
    _run(["open", "-g", f"dragonleap://via?exit={name}&through={through}"], timeout=10)
    if not _wait(lambda: vias().get(name) == want, 8):
        raise ValueError(f"{name} cannot go through {through} (one level only, and not itself); see control.log")
    return vias()


def add(name, conf):
    """Add or replace an exit from a WireGuard config file."""
    path = Path(conf).expanduser().resolve()
    if not re.fullmatch(r"[a-z0-9-]{1,15}", name) or not path.is_file():
        raise ValueError("usage: dragonctl add <name: a-z 0-9 -, up to 15> <config file>")
    _run(["open", "-g", "dragonleap://import?" + urlencode({"path": str(path), "name": name})], timeout=10)
    if not _wait(lambda: name in app_exits(), 10):
        raise ValueError(f"the app did not take {path.name}; see control.log")


def remove(name):
    _known(name)
    _run(["open", "-g", f"dragonleap://remove?exit={name}"], timeout=10)
    if not _wait(lambda: name not in app_configs(), 10):
        raise ValueError(f"{name} is still there; see control.log")


def set_exit(name):
    """Choose an exit ("none" for direct). Applies immediately; returns the new status."""
    if name != "none":
        _known(name)
    _app_choose(name)
    _wait(lambda: (app_exits().get(name) == "Connected") if name != "none"
          else not any(st in ("Connected", "Connecting", "Reasserting") for st in app_exits().values()), 15)
    return status()


def physical_gateway():
    rc, out = _run(["netstat", "-rn", "-f", "inet"], timeout=5)
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 4 and parts[0] == "default" and not re.match(r"(utun|lo|ipsec|ppp)", parts[-1]):
            return parts[1], parts[-1]
    return None, None


def network():
    gw, ifc = physical_gateway()
    return {"gateway": gw, "interface": ifc, "metered": gw in METERED_GATEWAYS}


def selection():
    """{"exit", "road", "layer", "warp"} as the app last reported it (layer "off" = none; warp = any layer on)."""
    sel = app_status().get("selection") or {"exit": "none", "road": "direct", "warp": False}
    sel.setdefault("layer", "warp" if sel.get("warp") else "off")   # an older app
    return sel


LAYER_PREFIX = "layer-"
OFF = ("off", "none", "无", "")


def is_layer(name):
    """A configuration that is a layer, not an exit (Routes.isLayer)."""
    return name == "warp" or name.startswith("warp-") or (name.startswith(LAYER_PREFIX) and len(name) > len(LAYER_PREFIX))


def layer_label(name):
    if name == "warp":
        return "WARP"
    if name.startswith("warp-"):
        return "WARP " + name[5:]
    return name[len(LAYER_PREFIX):] if name.startswith(LAYER_PREFIX) else name


def layers():
    """[{"name", "label", "ms", "loss_pct", "upload_kbps", "download_kbps", "blocked", ...}] for every layer set up,
    measured on top of the chosen exit and road (from the app; instant)."""
    st = app_status()
    if "layers" in st:
        return st["layers"]
    return [{"name": n, "label": layer_label(n)} for n in sorted(app_configs()) if is_layer(n)]


def resolve_layer(typed, have=None):
    """What a person typed -> a layer's configuration name, or "off" (Routes.resolve(layer:)). Raises if none matches."""
    if typed in OFF:
        return "off"
    names = [x["name"] for x in (layers() if have is None else have)]
    if typed in names:
        return typed
    if LAYER_PREFIX + typed in names:
        return LAYER_PREFIX + typed
    by_label = [n for n in names if layer_label(n).lower() == typed.lower()]
    if len(by_label) == 1:
        return by_label[0]
    raise ValueError(f"no layer {typed} (have: {' '.join(names) or 'none'}; add one with dragonctl layer add)")


def add_layer(name, conf):
    """Register a WireGuard config as a layer (WARP, another provider, your own server): it is stored as
    layer-<name>, never shows as an exit, and is never switched on by itself."""
    if not re.fullmatch(r"[a-z0-9]{1,9}", name):
        raise ValueError("layer name: a-z 0-9, up to 9, no dashes")
    add(LAYER_PREFIX + name, conf)
    return LAYER_PREFIX + name


def roads():
    """{exit: [roads]}: "direct" plus each relay copy ("oracle" for de-home-oracle)."""
    return app_status().get("roads") or {}


def roads_report():
    """The current choice, every road to every exit, and what each measured (from the app; instant)."""
    st = app_status()
    return {k: st.get(k) for k in ("selection", "roads", "road_quality")}


def road_quality():
    """{exit: {road: {"ms", "loss_pct", "end_to_end", "blocked", ...}}} as the app last measured it."""
    return app_status().get("road_quality") or {}


def resolve_road(exit, typed, have=None):
    """What a person typed -> a road id, as the app does (Routes.resolve): "direct", a relay name, or another
    exit by name or last word ("office" -> "via:de-office"). Raises if nothing matches."""
    have = roads() if have is None else have
    mine = have.get(exit, ["direct"])
    if typed in mine:
        return typed
    if typed in ("straight", "none", "直达"):
        return "direct"
    others = [e for e in have if e != exit]
    if typed in others and f"via:{typed}" in mine:
        return f"via:{typed}"
    word = [e for e in others if e.endswith("-" + typed) and f"via:{e}" in mine]
    if len(word) == 1:
        return f"via:{word[0]}"
    raise ValueError(f"no road {typed} to {exit} (have: {' '.join(mine)})")


def add_relay(name, endpoint, exit):
    """Register a UDP relay in front of `exit` (a copy of it with another endpoint; same key)."""
    from . import routes
    if not re.fullmatch(r"[a-z0-9]{1,12}", name):
        raise ValueError("relay name: a-z 0-9, up to 12, no dashes")
    _known(exit)
    out = routes._send("relay", **{"from": exit, "name": f"{exit}-{name}", "endpoint": endpoint})
    if not out.startswith("ok"):
        raise ValueError(out)
    return out


def select(exit=None, road=None, warp=None, layer=None):
    """Change any of exit, road and layer (None = leave it; layer "off" = none). warp=True/False is the older
    switch (WARP on / no layer). One reconnect; returns the new status."""
    if warp is not None and layer is None:
        layer = "warp" if warp else "off"
    if layer is not None:
        layer = resolve_layer(layer)
    q = {}
    have = roads()
    if exit is not None:
        if exit != "none" and have and exit not in have:
            raise ValueError(f"unknown exit: {exit} (have: {' '.join(sorted(have))})")
        q["exit"] = exit
    target = exit if exit is not None else selection().get("exit")
    if road is not None:
        if target in (None, "none"):
            raise ValueError("pick an exit first; a road leads to an exit")
        if have:
            road = resolve_road(target, road, have)
        q["road"] = road
    if layer is not None:
        q["layer"] = layer
    _run(["open", "-g", "dragonleap://select?" + urlencode(q)], timeout=10)

    def done():
        sel = app_status().get("selection") or {}
        ok = all(sel.get(k) == v for k, v in (("exit", exit), ("road", road)) if v is not None)
        if layer is not None:
            ok = ok and sel.get("layer", "warp" if sel.get("warp") else "off") == layer
        st = app_exits()
        on = sel.get("exit") != "none" or sel.get("layer", "off") != "off"
        return ok and (any(v == "Connected" for v in st.values()) if on else True)
    _wait(done, 15)
    return status()
