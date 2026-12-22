"""dragonctl --device NAME ...: the same verbs against another device (the iPhone) through the control plane.

The control plane (controlplane/server.mjs) holds each device's latest status and a queue of commands. This
module is only a client: it reads status and queues a command, then waits for the device to answer. It needs
a lease (a bearer token with a scope and an expiry) and the control plane's address:

  address   DRAGONLEAP_CP_URL, or "url" in ~/.config/dragonleap/controlplane.json
  lease     DRAGONLEAP_CP_TOKEN, else the macOS keychain item (service dragonleap-controlplane),
            else ~/.config/dragonleap/controlplane.token (refused unless only the owner can read it)
"""

import json
import os
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

HOME = Path(os.path.expanduser("~"))   # Path.home() raises for a service account with no home directory
CONFIG = HOME / ".config/dragonleap/controlplane.json"
TOKEN_FILE = HOME / ".config/dragonleap/controlplane.token"
KEYCHAIN_SERVICE = "dragonleap-controlplane"


class DeviceError(Exception):
    pass


def settings():
    """(base url, token)."""
    cfg = {}
    try:
        cfg = json.loads(CONFIG.read_text())
    except (OSError, ValueError):
        pass
    url = os.environ.get("DRAGONLEAP_CP_URL") or cfg.get("url")
    if not url:
        raise DeviceError(f"no control plane address: set DRAGONLEAP_CP_URL or put {{\"url\": ...}} in {CONFIG}")
    return url.rstrip("/"), token()


def token():
    t = os.environ.get("DRAGONLEAP_CP_TOKEN")
    if t:
        return t.strip()
    if sys.platform == "darwin":
        p = subprocess.run(["security", "find-generic-password", "-s", KEYCHAIN_SERVICE, "-w"], capture_output=True, text=True)
        if p.returncode == 0 and p.stdout.strip():
            return p.stdout.strip()
    try:
        mode = TOKEN_FILE.stat().st_mode
        if mode & (stat.S_IRWXG | stat.S_IRWXO):
            raise DeviceError(f"{TOKEN_FILE} must be readable only by you (chmod 600)")
        return TOKEN_FILE.read_text().strip()
    except OSError:
        raise DeviceError("no lease for the control plane: ask the owner for one (see docs/IPHONE.md)")


def call(method, path, body=None, timeout=70):
    base, tok = settings()
    req = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"authorization": f"Bearer {tok}", "content-type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        try:
            msg = json.load(e).get("error", "")
        except ValueError:
            msg = ""
        raise DeviceError(f"control plane said {e.code}: {msg}")
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise DeviceError(f"cannot reach the control plane: {getattr(e, 'reason', e)}")


def ago(s):
    if s is None:
        return "never"
    if s < 90:
        return f"{s} s ago"
    if s < 5400:
        return f"{round(s / 60)} min ago"
    return f"{round(s / 3600)} h ago"


def line(d):
    """One line for a person or an agent: what the device is doing, and how fresh that is."""
    st = d.get("status") or {}
    seen = d.get("last_seen_s_ago")
    if not st:
        return f"{d['name']} · no status yet (last contact {ago(seen)})"
    state = st.get("state", "unknown")
    net = st.get("network", "?")
    if state == "parked":
        head = f"{d['name']} · parked ({st.get('park_reason') or 'no reason given'}) on {net}"
    else:
        head = f"{d['name']} · tunnel {state} ({st.get('mode')}) on {net}"
        if st.get("exit"):
            head += f" via {st['exit']}"
        if st.get("handshake_age_s") is not None:
            head += f" · handshake {st['handshake_age_s']} s ago"
    od = st.get("on_demand") or {}
    head += f" · on-demand: cellular {'on' if od.get('cellular') else 'off'}, wifi {'on' if od.get('wifi') else 'off'}"
    if st.get("enabled") is False:
        head += " · turned down"
    tel = st.get("telemetry") or {}
    if tel.get("battery") is not None:
        head += f" · battery {round(tel['battery'] * 100)}%" + (f" {tel['charging']}" if tel.get("charging") else "")
        if tel.get("low_power"):
            head += ", low power mode"
    if st.get("power"):
        head += f" · power {st['power']}"
    stale = seen is not None and seen > 120
    return head + f" · seen {ago(seen)}" + (" (phone not answering: status may be old)" if stale else "")


COUNTERS = ("polls", "wakes", "pokes", "failures", "control_bytes", "tunnel_rx", "tunnel_tx", "cpu_s", "app_cpu_s")


def segments(history):
    """Split samples into runs with the same power setting, network and tunnel state, and work out what each
    run cost per hour. Counters only grow, so a run's cost is its last sample minus its first."""
    runs, cur = [], []
    for x in history:
        key = (x.get("power"), x.get("network"), x.get("state") == "parked")
        if cur and (key != cur[0][0] or x.get("since") != cur[-1][1].get("since")):
            runs.append(cur); cur = []
        cur.append((key, x))
    if cur:
        runs.append(cur)
    out = []
    for run in runs:
        (power, net, parked), a, b = run[0][0], run[0][1], run[-1][1]
        hours = (b["t"] - a["t"]) / 3600
        row = {"power": power, "network": net, "tunnel": "parked" if parked else "carrying", "from": a["t"], "to": b["t"],
               "minutes": round(hours * 60), "samples": len(run)}
        if hours > 0:
            for k in COUNTERS:
                if k in a and k in b:
                    row[k + "_per_h"] = round((b[k] - a[k]) / hours, 3 if k.endswith("cpu_s") else 1)
            if a.get("battery") is not None and b.get("battery") is not None and b.get("charging") != "charging" and a.get("charging") != "charging":
                row["battery_pct_per_h"] = round((a["battery"] - b["battery"]) * 100 / hours, 2)
        out.append(row)
    return out


def battery_text(name, rows):
    if not rows:
        return f"{name}: no telemetry in that window (is telemetry on, and has the phone checked in?)"
    lines = [f"{name}: cost per hour, by stretch of the same power setting, network and tunnel state"]
    for r in rows:
        when = time.strftime("%d %b %H:%M", time.localtime(r["from"]))
        bits = [f"{r.get('power') or '?'} · {r['network']} · {r['tunnel']} · from {when} for {r['minutes']} min"]
        if "battery_pct_per_h" in r:
            bits.append(f"battery −{r['battery_pct_per_h']}%/h")
        if "polls_per_h" in r:
            bits.append(f"{r['polls_per_h']:g} check-ins/h ({r.get('wakes_per_h', 0):g} with news, {r.get('pokes_per_h', 0):g} status sends)")
        if "cpu_s_per_h" in r:
            bits.append(f"CPU {r['cpu_s_per_h']:g} s/h")
        if "control_bytes_per_h" in r:
            bits.append(f"control {round(r['control_bytes_per_h'] / 1024, 1):g} KB/h")
        if r.get("tunnel_rx_per_h") or r.get("tunnel_tx_per_h"):
            bits.append(f"tunnel ↓{round(r.get('tunnel_rx_per_h', 0) / 1024):g} ↑{round(r.get('tunnel_tx_per_h', 0) / 1024):g} KB/h")
        if r.get("failures_per_h"):
            bits.append(f"{r['failures_per_h']:g} failed/h")
        lines.append("  " + " · ".join(bits))
    return "\n".join(lines)


def send(name, op, args=None, wait=25):
    r = call("POST", f"/v1/devices/{name}/commands", {"op": op, "args": args or {}, "wait": wait}, timeout=wait + 20)
    if r.get("state") != "done":
        raise DeviceError(f"queued {op} (command {r['id']}) but {name} has not answered within {wait} s: it is offline or asleep, and will do it when it next checks in")
    if not r.get("ok"):
        raise DeviceError(f"{name} refused {op}: {(r.get('result') or {}).get('error', 'no reason given')}")
    return r


def main(name, argv):
    """argv: what follows `--device NAME`."""
    want_json = "--json" in argv
    argv = [a for a in argv if a != "--json"]
    wait = 25
    if "--wait" in argv:
        i = argv.index("--wait")
        wait = int(argv[i + 1]); del argv[i:i + 2]
    verb, rest = (argv[0], argv[1:]) if argv else ("status", [])

    def out(obj, text):
        print(json.dumps(obj, indent=1, ensure_ascii=False) if want_json else text)

    try:
        if verb == "status":
            d = call("GET", f"/v1/devices/{name}")
            out(d, line(d))
        elif verb in ("up", "down"):
            r = send(name, verb, wait=wait)
            d = {"name": name, "status": r.get("device_status"), "last_seen_s_ago": r.get("last_seen_s_ago")}
            out(r, line(d))
        elif verb == "mode":
            if rest not in (["split"], ["full"]):
                raise DeviceError("usage: dragonctl --device NAME mode split|full")
            r = send(name, "mode", {"mode": rest[0]}, wait)
            out(r, line({"name": name, "status": r.get("device_status"), "last_seen_s_ago": r.get("last_seen_s_ago")}))
        elif verb in ("on-demand", "on_demand"):
            args = {}
            it = iter(rest)
            for k in it:
                v = next(it, None)
                if k not in ("cellular", "wifi") or v not in ("on", "off"):
                    raise DeviceError("usage: dragonctl --device NAME on-demand [cellular on|off] [wifi on|off]")
                args[k] = v == "on"
            if not args:
                d = call("GET", f"/v1/devices/{name}")
                return out(d, line(d))
            r = send(name, "on_demand", args, wait)
            out(r, line({"name": name, "status": r.get("device_status"), "last_seen_s_ago": r.get("last_seen_s_ago")}))
        elif verb == "power":
            if rest not in (["saver"], ["baseline"]):
                raise DeviceError("usage: dragonctl --device NAME power saver|baseline")
            r = send(name, "power", {"power": rest[0]}, wait)
            out(r, line({"name": name, "status": r.get("device_status"), "last_seen_s_ago": r.get("last_seen_s_ago")}))
        elif verb == "telemetry":
            if rest not in (["on"], ["off"]):
                raise DeviceError("usage: dragonctl --device NAME telemetry on|off")
            r = send(name, "telemetry", {"on": rest[0] == "on"}, wait)
            out(r, line({"name": name, "status": r.get("device_status"), "last_seen_s_ago": r.get("last_seen_s_ago")}))
        elif verb == "battery":
            hours = 24.0
            if rest[:1] == ["--hours"] and len(rest) > 1:
                hours = float(rest[1])
            elif rest:
                raise DeviceError("usage: dragonctl --device NAME battery [--hours H]")
            since = int(time.time() - hours * 3600)
            rows = segments(call("GET", f"/v1/devices/{name}/history?since={since}")["history"])
            out({"name": name, "since": since, "segments": rows}, battery_text(name, rows))
        else:
            raise DeviceError(f"{verb}: not available for a device yet (status, up, down, mode, on-demand, power, telemetry, battery)")
    except DeviceError as e:
        print(f"error: {e}", file=sys.stderr)
        sys.exit(1)


def devices(want_json=False):
    try:
        r = call("GET", "/v1/devices")
    except DeviceError as e:
        print(f"error: {e}", file=sys.stderr)
        sys.exit(1)
    print(json.dumps(r, indent=1) if want_json else "\n".join(line(d) for d in r["devices"]) or "no devices enrolled")
