"""Route rules and the route advisor's data, for agents (dragonctl routes/rule/propose/answer).

The app collects; this module reads and relays. Data: ~/Library/Application Support/DragonLeap/routes.json
  network    where the Mac is now ("DE·192.168.1.1": country and gateway)
  rules      what skips the exit: {kind: asn|domain|cidr, value, name, why, by, added}
  proposals  waiting for the user's yes in the panel: {id, rule, why, by, network}
  summary    per network and ASN: samples, direct_ms, exit_ms (medians), direct_ok, connections
  groups     the raw samples, for deeper analysis
Writes go through dragonleap:// URLs, so the app stays the only writer. A rule changes routes when
the exit reconnects (one or two seconds, done by the app).
"""

import json
import re
import subprocess
import time
import urllib.parse
import os
from pathlib import Path

HOME = Path(os.path.expanduser("~"))   # Path.home() raises for a service account with no home directory
FILE = HOME / "Library/Application Support/DragonLeap/routes.json"
LOG = HOME / "Library/Application Support/DragonLeap/control.log"


def load():
    try:
        return json.loads(FILE.read_text())
    except (OSError, ValueError):
        return {"rules": [], "proposals": [], "summary": [], "network": ""}


def report(top=15):
    """What an agent needs to judge: rules, open proposals, and this network's measurements."""
    d = load()
    here = [r for r in d.get("summary", []) if r.get("network") == d.get("network")]
    return {"network": d.get("network", ""), "rules": d.get("rules", []), "proposals": d.get("proposals", []),
            "here": here[:top], "other_networks": sorted({r["network"] for r in d.get("summary", [])} - {d.get("network")}),
            "updated_epoch": d.get("updated_epoch"), "data_file": str(FILE)}


def _send(host, **q):
    """Open dragonleap://host?q and wait for the app's answer line in control.log."""
    q = {k: v for k, v in q.items() if v not in (None, "")}
    start = LOG.stat().st_size if LOG.exists() else 0
    subprocess.run(["open", "-g", f"dragonleap://{host}?{urllib.parse.urlencode(q, quote_via=urllib.parse.quote)}"], timeout=10, check=False)
    for _ in range(50):
        time.sleep(0.2)
        try:
            with LOG.open() as f:
                f.seek(start)
                for line in f.read().splitlines():
                    parts = line.split(" ", 2)
                    if len(parts) == 3 and parts[1] == host:
                        return parts[2]
        except OSError:
            pass
    return "no answer from the app (is DragonLeap running?)"


def _addresses(name):
    """IPv4 addresses of this exact name, [] if it has none, None if the lookup itself failed."""
    try:
        r = subprocess.run(["/usr/bin/dig", "+short", "+time=3", "+tries=2", "A", name],
                           capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    if r.returncode != 0:
        return None
    return [x for x in r.stdout.split() if re.fullmatch(r"(\d+\.){3}\d+", x)]


def check_domain(rule):
    """A domain rule covers the addresses of that name and www.name, never other subdomains.
    Returns (refusal, note): the refusal is set when the rule would match nothing."""
    name = rule.strip().lower()
    if not re.fullmatch(r"([a-z0-9-]+\.)+[a-z]{2,}", name):
        return None, None   # an address, a range, a network number, or unreadable: the app judges
    got = [_addresses(name), _addresses("www." + name)]
    if any(got):
        return None, f"covers {name} and www.{name} only, not other subdomains"
    if None in got:
        return None, f"could not look up {name}, so the rule may match nothing"
    return (f"error {name} has no address, so the rule would match nothing. "
            "Domain rules don't cover subdomains: give the full hostname the app connects to"), None


def _checked(rule, send):
    refusal, note = check_domain(rule)
    if refusal:
        return refusal
    answer = send()
    return f"{answer} ({note})" if note and answer.startswith("ok") else answer


def add(rule, by="agent", why=None):
    return _checked(rule, lambda: _send("rule", add=rule, by=by, why=why))


def remove(key):
    if ":" not in key:   # accept the bare value
        for r in load().get("rules", []):
            if r["value"] == key.lower().removeprefix("as"):
                key = f"{r['kind']}:{r['value']}"
                break
    return _send("rule", remove=key)


def propose(rule, why, by="agent", here=False):
    return _checked(rule, lambda: _send("propose", rule=rule, why=why, by=by, here="1" if here else None))


def answer(pid, accept):
    return _send("proposal", id=pid, accept="1" if accept else "0")


def sample():
    return _send("advise")
