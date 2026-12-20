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
    stale = seen is not None and seen > 120
    return head + f" · seen {ago(seen)}" + (" (phone not answering: status may be old)" if stale else "")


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
        else:
            raise DeviceError(f"{verb}: not available for a device yet (status, up, down, mode, on-demand)")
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
