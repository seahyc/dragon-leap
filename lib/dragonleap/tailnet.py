"""dragonctl tailnet verbs: a client of dragond (local unix socket) and dragonplane (HTTPS, bearer token).

Contract: docs/tailnet/04-phase1-interfaces.md. Stdlib only, Python 3.9 (no tomllib, no match, no `X | Y`).
Secrets never go on argv or into output: keys come from --key-file or --key-stdin, the plane token from a
0600 file. Agents propose (exit, routes, acl); only approve/reject (human verbs, not in MCP) apply.
"""

import argparse
import http.client
import ipaddress
import json
import os
import re
import socket
import stat
import sys
import urllib.error
import urllib.parse
import urllib.request

# Linux runs dragond as a system service; macOS runs it as a per-user launch agent (deploy/dragond/macos).
def _default_socket():
    if sys.platform != "darwin":
        return "/run/dragonleap/dragond.sock"
    system = "/var/run/dragonleap/dragond.sock"   # the root TUN daemon (deploy/dragond/macos/install-daemon.sh)
    return system if os.path.exists(system) else os.path.expanduser("~/Library/Application Support/DragonLeap/tailnet/run/dragond.sock")


DEFAULT_SOCKET = _default_socket()
DEFAULT_TOKEN_FILE = "~/.config/dragonleap/plane.token"
USER_CONFIG = "~/.config/dragonleap/dragonleap.toml"
SYSTEM_CONFIG = "/etc/dragonleap/dragonleap.toml"
ACCOUNT_RE = re.compile(r"^[a-z][a-z0-9-]{1,31}$")

# Verbs this module owns (status and doctor stay in cli.py and call cmd_status / cmd_doctor).
VERBS = ("netmap", "ping", "up", "down", "logout", "exit", "pair", "device", "acl", "account", "derp-map",
         "audit", "proposals", "approve", "reject", "routes", "forward")


class TailnetError(Exception):
    """layer says what failed: config, dragond, plane or input. fix says what to do about it."""

    def __init__(self, layer, message, fix=None):
        Exception.__init__(self, message)
        self.layer, self.fix = layer, fix


# ---------------------------------------------------------------- TOML subset

class TomlError(ValueError):
    pass


_KEY = re.compile(r"^([A-Za-z0-9_-]+)\s*=\s*(.*)$")
_SECTION = re.compile(r"^\[\s*([A-Za-z0-9_-]+(?:\s*\.\s*[A-Za-z0-9_-]+)*)\s*\]\s*(#.*)?$")
_INT = re.compile(r"^[+-]?[0-9]+(?:_[0-9]+)*")
_ESC = {"\\": "\\", '"': '"', "n": "\n", "t": "\t", "r": "\r"}


def _scan(s, n):
    """One value at the start of s -> (value, rest). Strings, ints, bools and one-line lists of values."""
    if not s:
        raise TomlError("line %d: missing value" % n)
    c = s[0]
    if c == '"':
        out, i = [], 1
        while i < len(s):
            if s[i] == "\\":
                if i + 1 >= len(s) or s[i + 1] not in _ESC:
                    raise TomlError("line %d: unsupported escape in string" % n)
                out.append(_ESC[s[i + 1]])
                i += 2
            elif s[i] == '"':
                return "".join(out), s[i + 1:]
            else:
                out.append(s[i])
                i += 1
        raise TomlError("line %d: unterminated string" % n)
    if c == "'":
        j = s.find("'", 1)
        if j < 0:
            raise TomlError("line %d: unterminated string" % n)
        return s[1:j], s[j + 1:]
    if c == "[":
        items, rest = [], s[1:].lstrip()
        while True:
            if not rest:
                raise TomlError("line %d: unterminated list (multi-line lists are not supported)" % n)
            if rest[0] == "]":
                return items, rest[1:]
            v, rest = _scan(rest, n)
            if isinstance(v, list):
                raise TomlError("line %d: nested lists are not supported" % n)
            items.append(v)
            rest = rest.lstrip()
            if rest.startswith(","):
                rest = rest[1:].lstrip()
            elif not rest.startswith("]"):
                raise TomlError("line %d: expected , or ] in list" % n)
    for word, val in (("true", True), ("false", False)):
        if s.startswith(word) and not re.match(r"[A-Za-z0-9_]", s[len(word):len(word) + 1] or " "):
            return val, s[len(word):]
    m = _INT.match(s)
    if m:
        return int(m.group(0).replace("_", "")), s[m.end():]
    raise TomlError("line %d: unsupported value" % n)


def parse_toml(text):
    """The subset dragonleap.toml uses -> nested dict. Raises TomlError (line numbers, never the content)."""
    root, cur, seen = {}, None, set()
    cur = root
    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("["):
            m = _SECTION.match(line)
            if not m:
                raise TomlError("line %d: bad section header (arrays of tables are not supported)" % n)
            parts = [p.strip() for p in m.group(1).split(".")]
            if tuple(parts) in seen:
                raise TomlError("line %d: duplicate section" % n)
            seen.add(tuple(parts))
            cur = root
            for p in parts:
                cur = cur.setdefault(p, {})
                if not isinstance(cur, dict):
                    raise TomlError("line %d: section clashes with a key" % n)
            continue
        m = _KEY.match(line)
        if not m:
            raise TomlError("line %d: expected key = value" % n)
        key, val_text = m.group(1), m.group(2).strip()
        if key in cur:
            raise TomlError("line %d: duplicate key" % n)
        val, rest = _scan(val_text, n)
        rest = rest.strip()
        if rest and not rest.startswith("#"):
            raise TomlError("line %d: unexpected text after value" % n)
        cur[key] = val
    return root


# ---------------------------------------------------------------- config

def _read_toml(path, what):
    try:
        with open(os.path.expanduser(path), "r") as f:
            text = f.read()
    except (FileNotFoundError, PermissionError, NotADirectoryError):
        return {}
    try:
        return parse_toml(text)
    except TomlError as e:
        raise TailnetError("config", "%s config %s: %s" % (what, path, e), "fix or remove that file")


def _str_at(d, section, key, path):
    v = (d.get(section) or {}).get(key)
    if v is None:
        return None
    if not isinstance(v, str):
        raise TailnetError("config", "%s: [%s] %s must be a string" % (path, section, key), "fix that file")
    return v


def load_config(flags=None, env=None, user_path=USER_CONFIG, system_path=SYSTEM_CONFIG):
    """flags > env > user config > system config > defaults. -> {plane_url, token_file, socket, source: {..}}."""
    flags = flags or {}
    env = os.environ if env is None else env
    cfg = {"plane_url": "", "token_file": DEFAULT_TOKEN_FILE, "socket": DEFAULT_SOCKET}
    src = dict((k, "default") for k in cfg)
    keys = (("plane_url", "plane", "url", "DRAGONLEAP_PLANE_URL"),
            ("token_file", "plane", "token_file", "DRAGONLEAP_PLANE_TOKEN_FILE"),
            ("socket", "dragond", "socket", "DRAGOND_SOCKET"))
    for label, path in (("system", system_path), ("user", user_path)):
        d = _read_toml(path, label)
        for k, section, name, _ in keys:
            v = _str_at(d, section, name, path)
            if v:
                cfg[k], src[k] = v, label
    for k, section, name, envname in keys:
        if env.get(envname):
            cfg[k], src[k] = env[envname], "env"
        if flags.get(k):
            cfg[k], src[k] = flags[k], "flag"
    cfg["source"] = src
    return cfg


def classic_available():
    """The Classic app (Network Extension) only exists on macOS."""
    return sys.platform == "darwin"


# ---------------------------------------------------------------- secrets from files

def read_secret_file(path, what, mask):
    """The text of a file that must be owned by this user and have no bits in mask (0o177: 0600 or stricter)."""
    p = os.path.expanduser(path)
    try:
        st = os.stat(p)
    except OSError as e:
        raise TailnetError("config", "%s file %s: %s" % (what, p, e.strerror or "cannot read"),
                           "create it with mode 0600, e.g. (umask 077; cat > %s)" % p)
    if not stat.S_ISREG(st.st_mode):
        raise TailnetError("config", "%s file %s is not a regular file" % (what, p))
    if hasattr(os, "getuid") and st.st_uid != os.getuid():
        raise TailnetError("config", "%s file %s is not owned by you" % (what, p), "chown it to your user")
    if st.st_mode & mask:
        raise TailnetError("config", "%s file %s has mode %04o; it must be 0600 or stricter" % (what, p, st.st_mode & 0o777),
                           "chmod 600 %s" % p)
    try:
        with open(p, "r") as f:
            text = f.read().strip()
    except OSError as e:
        raise TailnetError("config", "%s file %s: %s" % (what, p, e.strerror or "cannot read"))
    if not text:
        raise TailnetError("config", "%s file %s is empty" % (what, p))
    return text


def read_token(cfg):
    return read_secret_file(cfg["token_file"], "plane token", 0o177)


def read_key(a):
    """The pre-auth key from --key-file (mode 0600 or stricter, no group/other access) or --key-stdin, else None."""
    kf, ks = getattr(a, "key_file", None), getattr(a, "key_stdin", False)
    if kf and ks:
        raise TailnetError("input", "give --key-file or --key-stdin, not both")
    if kf:
        return read_secret_file(kf, "key", 0o077)
    if ks:
        key = sys.stdin.read().strip()
        if not key:
            raise TailnetError("input", "--key-stdin: nothing on stdin")
        return key
    return None


# ---------------------------------------------------------------- dragond (HTTP over a unix socket)

class UnixConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout=15):
        http.client.HTTPConnection.__init__(self, "localhost", timeout=timeout)
        self.unix_path = path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self.unix_path)
        self.sock = s


def _api_error(layer, status, raw):
    try:
        e = json.loads(raw)["error"]
        return "%s (%s, HTTP %d)" % (e.get("message", "error"), e.get("code", "error"), status)
    except (ValueError, KeyError, TypeError, AttributeError):
        return "HTTP %d" % status


def dragond(cfg, method, path, body=None, timeout=15):
    sock = os.path.expanduser(cfg["socket"])
    data = None if body is None else json.dumps(body).encode()
    conn = UnixConnection(sock, timeout)
    try:
        conn.request(method, path, body=data, headers={"Content-Type": "application/json"} if data is not None else {})
        r = conn.getresponse()
        raw = r.read()
    except FileNotFoundError:
        raise TailnetError("dragond", "dragond is not running (no socket at %s)" % sock,
                           "start the dragond service, or point --socket / DRAGOND_SOCKET at its socket")
    except ConnectionRefusedError:
        raise TailnetError("dragond", "dragond is not accepting connections on %s" % sock,
                           "restart the dragond service (a stale socket file is left over)")
    except PermissionError:
        raise TailnetError("dragond", "no permission to use the dragond socket %s" % sock,
                           "join the group that owns the socket, or run as that user")
    except (socket.timeout, OSError, http.client.HTTPException) as e:
        raise TailnetError("dragond", "dragond did not answer on %s: %s" % (sock, e), "check the dragond service logs")
    finally:
        conn.close()
    if r.status >= 400:
        raise TailnetError("dragond", _api_error("dragond", r.status, raw))
    try:
        return json.loads(raw) if raw.strip() else {}
    except ValueError:
        raise TailnetError("dragond", "dragond sent a reply that is not JSON")


# ---------------------------------------------------------------- dragonplane (HTTPS + bearer token)

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kw):
        return None   # never forward the bearer token to another place


def _loopback(host):
    return host in ("localhost", "127.0.0.1", "::1", "[::1]")


def plane_base(cfg):
    url = (cfg.get("plane_url") or "").rstrip("/")
    if not url:
        raise TailnetError("config", "no plane URL is configured",
                           "set [plane] url in %s, DRAGONLEAP_PLANE_URL, or pass --plane-url" % USER_CONFIG)
    u = urllib.parse.urlsplit(url)
    if u.scheme != "https" and not (u.scheme == "http" and _loopback(u.hostname or "")):
        raise TailnetError("config", "the plane URL must be https:// (the bearer token would travel in clear)", "use https://")
    return url


def plane(cfg, method, path, body=None, query=None, timeout=20):
    base = plane_base(cfg)
    token = read_token(cfg)
    url = base + path + ("?" + urllib.parse.urlencode(query) if query else "")
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + token)
    req.add_header("Accept", "application/json")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    handlers = [_NoRedirect()]
    if _loopback(urllib.parse.urlsplit(base).hostname or ""):
        handlers.append(urllib.request.ProxyHandler({}))
    try:
        with urllib.request.build_opener(*handlers).open(req, timeout=timeout) as r:
            raw = r.read()
    except urllib.error.HTTPError as e:
        msg = _api_error("plane", e.code, e.read())
        fix = None
        if e.code == 401:
            fix = "the plane rejected the token: check %s holds a current token" % cfg["token_file"]
        elif e.code == 403:
            fix = "this token lacks the scope for that action: ask the plane admin for one that has it"
        raise TailnetError("plane", "plane: " + msg, fix)
    except (urllib.error.URLError, socket.timeout, OSError, http.client.HTTPException) as e:
        why = getattr(e, "reason", e)
        raise TailnetError("plane", "cannot reach the plane at %s: %s" % (base, why),
                           "check the URL, your network, and that dragonplane is up")
    try:
        return json.loads(raw) if raw.strip() else {}
    except ValueError:
        raise TailnetError("plane", "the plane sent a reply that is not JSON")


def _q(x):
    return urllib.parse.quote(str(x), safe="")


def _need(text, what):
    if not text or not str(text).strip():
        raise TailnetError("input", "%s is required" % what)
    return str(text).strip()


# ---------------------------------------------------------------- operations (shared by the CLI and MCP)

def op_status(cfg):
    return dragond(cfg, "GET", "/v1/status")


def op_doctor(cfg):
    return dragond(cfg, "GET", "/v1/doctor", timeout=90)


def op_netmap(cfg, source="local", account=None):
    if source == "plane":
        return plane(cfg, "GET", "/v1/netmap", query={"account": account} if account else None)
    return dragond(cfg, "GET", "/v1/netmap")


def op_ping(cfg, peer):
    return dragond(cfg, "POST", "/v1/ping", {"peer": _need(peer, "peer")}, timeout=30)


def op_up(cfg, server=None, key=None, hostname="", accept_dns=True, routes=(), exit_node=False):
    body = {"accept_dns": bool(accept_dns), "advertise_routes": list(routes), "advertise_exit_node": bool(exit_node)}
    if server:
        body["control_url"] = server
    if key:
        body["auth_key"] = key
    if hostname:
        body["hostname"] = hostname
    return dragond(cfg, "POST", "/v1/up", body, timeout=90)


def op_down(cfg):
    return dragond(cfg, "POST", "/v1/down", {})


def op_logout(cfg):
    return dragond(cfg, "POST", "/v1/logout", {})


def op_exit_set(cfg, peer):
    return dragond(cfg, "POST", "/v1/exit", {"peer": _need(peer, "peer (a name, an IP, or none)")})


def op_propose(cfg, kind, value, why, by="agent"):
    """Exit and routes proposals go to dragond; nothing changes until the user approves."""
    if kind == "routes":
        try:
            value = str(ipaddress.ip_network(_need(value, "cidr"), strict=False))
        except ValueError:
            raise TailnetError("input", "not an IPv4/IPv6 range: %s" % value, "give a CIDR like 192.0.2.0/24")
    return dragond(cfg, "POST", "/v1/proposals", {"kind": kind, "value": _need(value, "value"),
                                                  "why": _need(why, "--why"), "by": by or "agent"})


def op_proposals(cfg):
    return dragond(cfg, "GET", "/v1/proposals")


def op_answer(cfg, pid, yes):
    return dragond(cfg, "POST", "/v1/proposals/%s/answer" % _q(pid), {"answer": "yes" if yes else "no"})


def op_devices(cfg, account=None):
    return plane(cfg, "GET", "/v1/devices", query={"account": account} if account else None)


def op_device(cfg, did):
    return plane(cfg, "GET", "/v1/devices/%s" % _q(did))


def op_revoke(cfg, did, reason):
    return plane(cfg, "DELETE", "/v1/devices/%s" % _q(did), {"reason": _need(reason, "--reason")})


def op_acl_get(cfg):
    return plane(cfg, "GET", "/v1/acl")


def op_acl_validate(cfg, policy):
    return plane(cfg, "POST", "/v1/acl/validate", {"policy": policy})


def op_acl_apply(cfg, policy, reason):
    return plane(cfg, "PUT", "/v1/acl", {"policy": policy, "reason": _need(reason, "--reason")})


def op_acl_propose(cfg, policy, why, by="agent"):
    if not isinstance(policy, dict):
        raise TailnetError("input", "policy must be a JSON object")
    return plane(cfg, "POST", "/v1/acl/proposals", {"policy": policy, "why": _need(why, "--why"), "by": by or "agent"})


def op_acl_proposals(cfg):
    return plane(cfg, "GET", "/v1/acl/proposals")


def op_acl_decide(cfg, pid, approve, reason=None):
    if approve:
        reason = _need(reason, "--reason (approving applies the policy)")
    return plane(cfg, "POST", "/v1/acl/proposals/%s/%s" % (_q(pid), "approve" if approve else "reject"), {"reason": reason or ""})


def op_derp_map(cfg):
    return plane(cfg, "GET", "/v1/derp-map")


def op_audit(cfg, limit=100):
    return plane(cfg, "GET", "/v1/audit", query={"limit": int(limit)})


def op_account_create(cfg, name):
    if not ACCOUNT_RE.match(name or ""):
        raise TailnetError("input", "account names are 2-32 characters: a-z, 0-9, -, starting with a letter")
    return plane(cfg, "POST", "/v1/accounts", {"name": name})


def op_pair(cfg, account=None, ttl="10m", tags=(), key_out=None):
    """Create a single-use pairing key. The key goes to a 0600 file, never into the returned data."""
    fd = None
    if key_out:
        path = os.path.expanduser(key_out)
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except OSError as e:
            raise TailnetError("input", "cannot create key file %s: %s" % (path, e.strerror), "pick a new path; an existing file is never overwritten")
    body = {"ttl": ttl, "tags": list(tags)}
    if account:
        body["account"] = account
    try:
        r = plane(cfg, "POST", "/v1/pairings", body)
        key = r.pop("key", None)
        r.pop("uri", None)   # it carries the key
        if not key:
            raise TailnetError("plane", "the plane returned no pairing key")
        if fd is not None:
            os.write(fd, (key + "\n").encode())
    except Exception:
        if fd is not None:
            os.close(fd)
            fd = None
            try:
                os.unlink(os.path.expanduser(key_out))
            except OSError:
                pass
        raise
    if fd is not None:
        os.close(fd)
        r["key_file"] = os.path.expanduser(key_out)
        if r.get("up_command"):
            r["up_command"] = r["up_command"].replace("KEYFILE", r["key_file"])
    return r, key


# ---------------------------------------------------------------- status merge

def merge_status(classic, t, t_error=None):
    """Classic status (macOS) and/or the tailnet status -> the status dragonctl prints, or None if neither.

    Classic only: unchanged, byte for byte. Classic and tailnet: Classic plus a `tailnet` key. Tailnet only
    (Linux): the tailnet status is the result, also under `tailnet`, so failing_layer, path and health are
    at the top level and at the same place on every host."""
    if t is None:
        if classic is None:
            return None
        return dict(classic, tailnet_error=t_error) if t_error else classic
    if classic is not None:
        return dict(classic, tailnet=t)
    out = dict(t)
    for k in ("failing_layer", "path", "health"):
        out[k] = t.get(k)
    out["tailnet"] = t
    return out


def _optional(fn, cfg):
    """(result, error): a missing dragond socket is not an error where Classic carries the status."""
    try:
        return fn(cfg), None
    except TailnetError as e:
        if e.layer != "dragond":
            raise
        missing = not os.path.exists(os.path.expanduser(cfg["socket"]))
        return None, None if missing else str(e)


# ---------------------------------------------------------------- human rendering

STATES = {"connected": "Connected", "degraded": "Degraded", "needs_login": "Needs login", "stopped": "Stopped",
          "starting": "Starting", "error": "Error"}
LAYER_FIX = {
    "engine": "the tailscale engine is not running: restart dragond (dragonctl up, if it was taken down)",
    "auth": "this device is not logged in: get a key with `dragonctl pair` on a signed-in machine, then `dragonctl up --server URL --key-file FILE`",
    "control": "the control plane is unreachable: check the plane URL, this network, and that dragonplane is up",
    "derp": "no relay answers: check that UDP/TLS to the relay is allowed on this network, or add a relay region",
    "dns": "MagicDNS is failing: check the resolver the engine set up, or run `dragonctl up --no-accept-dns`",
    "path": "peers are reachable only through relays: a firewall or NAT is blocking direct paths",
}


def row(label, text):
    return "%-9s%s" % (label + ":", text)


def headline(t):
    d = t.get("detail")
    return "%s · %s" % (STATES.get(t.get("state"), t.get("state") or "unknown"), t.get("health", "unknown")) + (": %s" % d if d else "")


def _layer_by_name(t, name):
    for layer in t.get("layers") or []:
        if layer.get("name") == name:
            return layer
    return {}


def render_status(t, full=False):
    out = [headline(t)]
    fl = t.get("failing_layer")
    if fl:
        d = _layer_by_name(t, fl).get("detail")
        out.append(row("failing", fl + (" (%s)" % d if d else "")))
    fix = t.get("suggested_fix") or (LAYER_FIX.get(fl) if fl else None)
    if fix:
        out.append(row("fix", fix))
    p = t.get("path") or {}
    if p.get("summary"):
        out.append(row("path", "%s (direct %s, relay %s, none %s)" % (p["summary"], p.get("direct", 0), p.get("derp", 0), p.get("none", 0))
                       + (", home relay %s" % p["home_derp"] if p.get("home_derp") else "")))
    me = t.get("self") or {}
    if me.get("hostname") or me.get("ips"):
        out.append(row("self", "%s %s" % (me.get("hostname", ""), ",".join(me.get("ips") or [])) + ("" if not me.get("control_url") else " via " + me["control_url"])))
    if full:
        for layer in t.get("layers") or []:
            st = "skip" if layer.get("skipped") else ("ok  " if layer.get("ok") else "FAIL")
            out.append(row("layer", "%s %-7s %s%s" % (st, layer.get("name", ""), layer.get("detail") or "", " %s ms" % layer["ms"] if layer.get("ms") is not None else "")).rstrip())
        for peer in t.get("peers") or []:
            out.append(row("peer", "%-16s %-6s %s" % (peer.get("name", ""), peer.get("path", "none") if peer.get("online") else "offline", peer.get("endpoint") or peer.get("relay") or "")).rstrip())
    co = t.get("coexistence") or {}
    if co.get("foreign_tailscale"):
        out.append(row("warning", "another Tailscale is running on this host" + (": " + co["note"] if co.get("note") else "")))
    return "\n".join(out)


def render_doctor(t):
    out = [render_status(t, full=True)]
    probes = t.get("probes") or []
    if isinstance(probes, dict):
        probes = [dict(v if isinstance(v, dict) else {"ok": bool(v)}, name=k) for k, v in probes.items()]
    for pr in probes:
        out.append(row("probe", "%s %s %s" % ("ok  " if pr.get("ok") else "FAIL", pr.get("name", ""), pr.get("detail") or pr.get("error") or "")).rstrip())
    if t.get("verdict"):
        out.append(row("verdict", str(t["verdict"])))
    return "\n".join(out)


def render_netmap(m):
    if "peers" in m:
        me = m.get("self") or {}
        out = [row("self", "%s %s" % (me.get("hostname") or me.get("name", ""), ",".join(me.get("ips") or [])))]
        for p in m["peers"]:
            out.append(row("peer", "%-16s %-16s %-7s %s" % (p.get("name", ""), ",".join(p.get("ips") or []), p.get("path", "none") if p.get("online") else "offline", p.get("endpoint") or p.get("relay") or "")).rstrip())
        return "\n".join(out)
    out = [row("domain", m.get("base_domain", ""))]
    for d in m.get("devices") or []:
        acc = d.get("accessible_from")
        out.append(row("device", "%-4s %-16s %-8s %-16s %s%s" % (d.get("id", ""), d.get("name", ""), d.get("account", ""), ",".join(d.get("ips") or []),
                                                                 "online" if d.get("online") else "offline", "" if acc is None else ", reachable from %d" % len(acc))))
    return "\n".join(out)


def render_ping(r):
    if not r.get("ok"):
        return "no answer from the peer (%s)" % (r.get("error") or "no reply") + "\nfix:     check `dragonctl status` for the failing layer, and that the peer is online"
    via = r.get("endpoint") if r.get("path") == "direct" else "relay %s" % r.get("relay", "")
    return "%s, %s ms via %s" % (r.get("path", "?"), r.get("latency_ms", "?"), via)


def render_devices(r):
    ds = r.get("devices") or []
    return "\n".join("%-4s %-16s %-8s %-16s %s  last seen %s" % (d.get("id", ""), d.get("name", ""), d.get("account", ""), ",".join(d.get("ips") or []),
                                                               "online " if d.get("online") else "offline", (d.get("last_seen") or "never")[:19]) for d in ds) or "no devices"


def render_device(d):
    rt = d.get("routes") or {}
    out = [row("id", "%s  %s" % (d.get("id", ""), d.get("name", ""))), row("dns", d.get("dns_name") or ""), row("account", d.get("account", "")),
           row("ips", ",".join(d.get("ips") or [])), row("online", "yes" if d.get("online") else "no, last seen %s" % (d.get("last_seen") or "never"))]
    if d.get("tags"):
        out.append(row("tags", ",".join(d["tags"])))
    if rt.get("advertised") or rt.get("approved"):
        out.append(row("routes", "advertised %s, approved %s" % (",".join(rt.get("advertised") or []) or "none", ",".join(rt.get("approved") or []) or "none")))
    if d.get("expires_at"):
        out.append(row("expires", d["expires_at"]))
    return "\n".join(out)


def render_acl(r):
    p = r.get("policy") or {}
    out = [row("acl", "updated %s by %s" % ((r.get("updated_at") or "never")[:19], r.get("updated_by") or "nobody"))]
    for g, members in sorted((p.get("groups") or {}).items()):
        out.append(row("group", "%s: %s" % (g, ",".join(members))))
    for tag, owners in sorted((p.get("tag_owners") or {}).items()):
        out.append(row("tag", "%s owned by %s" % (tag, ",".join(owners))))
    for i, rule in enumerate(p.get("rules") or [], 1):
        dst = " ".join("%s:%s" % (x.get("to"), x.get("ports", "*")) for x in rule.get("dst") or [])
        out.append(row("rule", "%d %s %s -> %s%s" % (i, rule.get("action", "accept"), ",".join(rule.get("src") or []), dst, " proto " + rule["proto"] if rule.get("proto") else "")))
    if not p.get("rules"):
        out.append(row("rule", "none: everything between accounts is denied (each account still reaches its own devices)"))
    return "\n".join(out)


def render_validate(r):
    if r.get("ok"):
        return "policy is valid"
    return "\n".join(["policy is NOT valid:"] + ["  " + e for e in r.get("errors") or ["unknown error"]] + ["fix:     correct the policy file and run `dragonctl acl validate FILE` again"])


def render_proposals(r):
    ps = r.get("proposals") or []
    out = []
    for p in ps:
        what = "%s %s" % (p["kind"], p.get("value", "")) if "kind" in p else p.get("diff_summary", "acl change")
        out.append("%-5s %-8s %-28s by %-10s %s" % (p.get("id", ""), p.get("status", "open"), what, p.get("by", ""), p.get("why", "")))
    return "\n".join(out) or "no proposals"


def _regions(m):
    for k, v in m.items():
        if k.lower() == "regions" and isinstance(v, (dict, list)):
            return v.values() if isinstance(v, dict) else v
    return None


def render_derp(m):
    regs = _regions(m)
    if regs is None:
        return json.dumps(m, indent=1)
    out = []
    for r in regs:
        g = lambda *ks: next((r[k] for k in ks if k in r), "")
        nodes = ",".join(str(n.get("HostName") or n.get("hostname") or n.get("name") or "") for n in g("Nodes", "nodes") or [])
        out.append("%-5s %-8s %-20s %s" % (g("RegionID", "id", "region_id"), g("RegionCode", "code"), g("RegionName", "name"), nodes))
    return "\n".join(out) or "no relay regions"


def render_audit(r):
    return "\n".join("%s  %-14s %-18s %-22s %s%s" % ((e.get("ts") or "")[:19], e.get("actor", ""), e.get("action", ""), e.get("target", ""),
                                                  "ok" if e.get("ok", True) else "FAILED", "  " + e["reason"] if e.get("reason") else "") for e in r.get("events") or []) or "no events"


def render_pair(r, key_shown):
    out = [row("paired", "account %s, expires %s, %s" % (r.get("account", "?"), r.get("expires_at", "?"), "single use" if r.get("single_use", True) else "reusable"))]
    if r.get("key_file"):
        out.append(row("key", "written to %s (mode 0600)" % r["key_file"]))
    if key_shown:
        out.append(row("key", key_shown + "   (shown once; do not paste it into a chat)"))
    cmd = r.get("up_command") or "dragonctl up --server %s --key-file KEYFILE" % r.get("login_server", "URL")
    out.append(row("then", "on the new device, put the key in a file (mode 0600) and run:\n         " + cmd))
    return "\n".join(out)


# ---------------------------------------------------------------- argparse

def common_parser():
    p = argparse.ArgumentParser(add_help=False)
    p.add_argument("--plane-url", dest="plane_url", default=argparse.SUPPRESS, help="dragonplane URL (else DRAGONLEAP_PLANE_URL or config)")
    p.add_argument("--token-file", dest="token_file", default=argparse.SUPPRESS, help="0600 file with the plane token (else DRAGONLEAP_PLANE_TOKEN_FILE or config)")
    p.add_argument("--socket", default=argparse.SUPPRESS, help="dragond socket (else DRAGOND_SOCKET or config)")
    return p


def add_parsers(sub, common):
    def verb(parent, name, help, json_flag=True):
        p = parent.add_parser(name, parents=[common], help=help, description=help)
        if json_flag:
            p.add_argument("--json", action="store_true")
        return p

    def nested(name, help):
        p = sub.add_parser(name, help=help, description=help)
        return p.add_subparsers(dest="sub", metavar="verb", required=True)

    def why(p, by=True):
        p.add_argument("--why", required=True, help="the evidence or reason, shown to the user")
        if by:
            p.add_argument("--by", default="agent", help="who proposes (default agent)")

    p = verb(sub, "netmap", "peers this device can see (dragond); --plane for the whole tailnet (from the plane)")
    p.add_argument("--plane", action="store_true", dest="from_plane"); p.add_argument("--account")
    verb(sub, "ping", "ping a peer (path and latency)").add_argument("peer")
    p = verb(sub, "up", "(only when asked) bring this device onto the tailnet")
    p.add_argument("--server", help="control plane URL (needed with a key)")
    p.add_argument("--key-file", help="file with the pairing key (mode 0600)")
    p.add_argument("--key-stdin", action="store_true", help="read the pairing key from stdin")
    p.add_argument("--hostname", default="")
    p.add_argument("--no-accept-dns", action="store_true")
    p.add_argument("--advertise-route", action="append", default=[], metavar="CIDR")
    p.add_argument("--advertise-exit-node", action="store_true")
    verb(sub, "down", "(only when asked) stop the data plane; keep the node key")
    verb(sub, "logout", "(only when asked) forget this device on the engine side")
    ex = nested("exit", "choose or propose an exit node")
    p = verb(ex, "set", "(only when asked) use this peer as the exit node, or none"); p.add_argument("peer")
    p = verb(ex, "propose", "propose an exit node; nothing changes until the user approves"); p.add_argument("peer"); why(p)
    p = verb(sub, "routes", "routes: `routes propose <cidr>` suggests advertising a range; plain `routes` is the Classic report")
    p.add_argument("sub", nargs="?", choices=["propose"]); p.add_argument("cidr", nargs="?"); p.add_argument("--why"); p.add_argument("--by", default="agent")
    p = verb(sub, "pair", "(only when asked) make a single-use pairing key for another device")
    p.add_argument("--account"); p.add_argument("--ttl", default="10m"); p.add_argument("--tag", action="append", default=[])
    p.add_argument("--key-out", metavar="FILE", help="write the key here (mode 0600); it is never printed to a pipe")
    dv = nested("device", "devices on the plane")
    p = verb(dv, "list", "devices on the tailnet"); p.add_argument("--account")
    verb(dv, "show", "one device").add_argument("id")
    p = verb(dv, "revoke", "(only when asked) remove a device from every netmap"); p.add_argument("id"); p.add_argument("--reason", required=True)
    acl = nested("acl", "the access policy")
    verb(acl, "show", "the current policy")
    verb(acl, "validate", "dry-run a policy file").add_argument("file")
    p = verb(acl, "apply", "(only when asked) apply a policy file now"); p.add_argument("file"); p.add_argument("--reason", required=True)
    p = verb(acl, "propose", "propose a policy file; nothing changes until the user approves"); p.add_argument("file"); why(p)
    verb(acl, "proposals", "policy proposals")
    verb(sub, "derp-map", "the effective relay map")
    p = sub.add_parser("forward", help="forward a local port to one tailnet host:port through dragond's SOCKS5 proxy (runs until stopped)",
                       description="Listen on a loopback port and forward every connection to ONE tailnet host and port, for tools that cannot use a SOCKS5 proxy. Runs in the foreground; run it as a service.")
    p.add_argument("listen", metavar="LISTEN", help="local host:port, e.g. 127.0.0.1:18124")
    p.add_argument("target", metavar="TARGET", help="tailnet host:port, e.g. home-pi.dragon.internal:8123")
    p.add_argument("--socks", default="127.0.0.1:1056", help="dragond's SOCKS5 proxy (default 127.0.0.1:1056)")
    p.add_argument("--allow-nonloopback", action="store_true", help="listen on a non-loopback address (exposes the target to that network)")
    p.add_argument("--direct", action="store_true", help="dial TARGET directly instead of through SOCKS5: relay this device's tailnet address to a loopback service (TUN mode delivers tailnet traffic to the tailnet address, not to 127.0.0.1)")
    verb(sub, "audit", "recent changes on the plane").add_argument("--limit", type=int, default=100)
    ac = nested("account", "accounts on the plane")
    verb(ac, "create", "(only when asked) create an account").add_argument("name")
    verb(sub, "proposals", "exit and routes proposals waiting for the user")
    for name, helptext in (("approve", "the user approves a proposal; this applies it"), ("reject", "the user rejects a proposal")):
        p = verb(sub, name, "(human decision, only when the user says so) " + helptext)
        p.add_argument("id")
        p.add_argument("--acl", action="store_true", help="the id is an ACL proposal on the plane (default: a dragond exit/routes proposal)")
        p.add_argument("--reason", help="why (required to approve an ACL proposal)")


def load_policy(path):
    try:
        with open(os.path.expanduser(path), "r") as f:
            doc = json.load(f)
    except OSError as e:
        raise TailnetError("input", "cannot read %s: %s" % (path, e.strerror))
    except ValueError as e:
        raise TailnetError("input", "%s is not valid JSON: %s" % (path, e), "the policy file is JSON: see `dragonctl acl show --json`")
    if isinstance(doc, dict) and isinstance(doc.get("policy"), dict):
        doc = doc["policy"]   # accept the `acl show --json` shape
    if not isinstance(doc, dict):
        raise TailnetError("input", "%s must hold a JSON object" % path)
    return doc


def emit(a, data, text):
    print(json.dumps(data, indent=1, ensure_ascii=False) if a.json else text)


def _flags(a):
    return dict((k, getattr(a, k)) for k in ("plane_url", "token_file", "socket") if getattr(a, k, None))


def config_for(a):
    return load_config(_flags(a))


def _fail(e):
    sys.stderr.write("error (%s): %s\n" % (e.layer, e))
    if e.fix:
        sys.stderr.write(row("fix", e.fix) + "\n")
    return 1


def run(a):
    """Dispatch a parsed tailnet verb. Returns the exit code."""
    try:
        if a.cmd == "forward":   # needs no config, and a service account may have no home directory to read it from
            return run_forward(a)
        return _run(a, config_for(a))
    except TailnetError as e:
        return _fail(e)


def run_forward(a):
    from . import forward
    try:
        forward.run(a.listen, a.target, a.socks, a.allow_nonloopback, lambda m: print(m, flush=True), a.direct)
    except forward.ForwardError as e:
        raise TailnetError("input", str(e))
    return 0


def _run(a, cfg):
    c = a.cmd
    if c == "netmap":
        r = op_netmap(cfg, "plane" if a.from_plane else "local", a.account)
        emit(a, r, render_netmap(r))
    elif c == "ping":
        r = op_ping(cfg, a.peer)
        emit(a, r, render_ping(r))
        return 0 if r.get("ok") else 1
    elif c == "up":
        key = read_key(a)
        if key and not a.server:
            raise TailnetError("input", "--server is required with a key")
        for cidr in a.advertise_route:
            check_cidr(cidr)
        r = op_up(cfg, a.server, key, a.hostname, not a.no_accept_dns, a.advertise_route, a.advertise_exit_node)
        emit(a, r, render_status(r))
    elif c in ("down", "logout"):
        r = (op_down if c == "down" else op_logout)(cfg)
        emit(a, r, render_status(r) if r.get("schema") else "ok")
    elif c == "exit":
        if a.sub == "set":
            r = op_exit_set(cfg, a.peer)
            emit(a, r, "exit node: %s" % a.peer if a.peer != "none" else "exit node cleared")
        else:
            r = op_propose(cfg, "exit", a.peer, a.why, a.by)
            emit(a, r, "proposed exit node %s (id %s); nothing changes until the user approves" % (a.peer, r.get("id", "?")))
    elif c == "routes":
        if a.sub != "propose" or not a.cidr or not a.why:
            raise TailnetError("input", "usage: dragonctl routes propose <cidr> --why \"...\"")
        r = op_propose(cfg, "routes", a.cidr, a.why, a.by)
        emit(a, r, "proposed advertising %s (id %s); nothing changes until the user approves" % (a.cidr, r.get("id", "?")))
    elif c == "pair":
        key_out = a.key_out
        if not key_out and not sys.stdout.isatty():
            raise TailnetError("input", "refusing to print a pairing key to a pipe", "use --key-out FILE (mode 0600 is set for you)")
        r, key = op_pair(cfg, a.account, a.ttl, a.tag, key_out)
        emit(a, r, render_pair(r, None if key_out else key))
    elif c == "device":
        if a.sub == "list":
            r = op_devices(cfg, a.account)
            emit(a, r, render_devices(r))
        elif a.sub == "show":
            r = op_device(cfg, a.id)
            emit(a, r, render_device(r))
        else:
            r = op_revoke(cfg, a.id, a.reason)
            emit(a, r, "revoked device %s; it leaves every netmap on the next map update" % a.id)
    elif c == "acl":
        if a.sub == "show":
            r = op_acl_get(cfg)
            emit(a, r, render_acl(r))
        elif a.sub == "validate":
            r = op_acl_validate(cfg, load_policy(a.file))
            emit(a, r, render_validate(r))
            return 0 if r.get("ok") else 1
        elif a.sub == "apply":
            r = op_acl_apply(cfg, load_policy(a.file), a.reason)
            emit(a, r, "policy applied")
        elif a.sub == "propose":
            r = op_acl_propose(cfg, load_policy(a.file), a.why, a.by)
            emit(a, r, "proposed a policy change (id %s); nothing changes until the user approves: dragonctl approve --acl %s --reason \"...\"" % (r.get("id", "?"), r.get("id", "ID")))
        else:
            r = op_acl_proposals(cfg)
            emit(a, r, render_proposals(r))
    elif c == "derp-map":
        r = op_derp_map(cfg)
        emit(a, r, render_derp(r))
    elif c == "audit":
        r = op_audit(cfg, a.limit)
        emit(a, r, render_audit(r))
    elif c == "account":
        r = op_account_create(cfg, a.name)
        emit(a, r, "account %s ready" % a.name)
    elif c == "proposals":
        r = op_proposals(cfg)
        emit(a, r, render_proposals(r))
    elif c in ("approve", "reject"):
        yes = c == "approve"
        if a.acl:
            r = op_acl_decide(cfg, a.id, yes, a.reason)
        else:
            try:
                r = op_answer(cfg, a.id, yes)
            except TailnetError as e:
                if "not_found" in str(e) or "HTTP 404" in str(e):
                    e.fix = "if %s is an ACL proposal, add --acl (see `dragonctl acl proposals`)" % a.id
                raise
        emit(a, r, "%s %s" % ("approved and applied" if yes else "rejected", a.id))
    return 0


def check_cidr(cidr):
    try:
        ipaddress.ip_network(cidr, strict=False)
    except ValueError:
        raise TailnetError("input", "not an IPv4/IPv6 range: %s" % cidr, "give a CIDR like 192.0.2.0/24")


def cmd_status(a, classic, show):
    """dragonctl status: classic is core.status() on macOS (else None); show renders it. -> exit code."""
    cfg = config_for(a)
    try:
        t, err = _optional(op_status, cfg) if classic is not None else (op_status(cfg), None)
    except TailnetError as e:
        if e.layer == "dragond":
            e.args = ("no tailnet status: %s; the Classic app is not available on this host either" % e,)
        return _fail(e)
    m = merge_status(classic, t, err)
    if a.json:
        print(json.dumps(m, ensure_ascii=False))
    elif classic is None:
        print(render_status(t))
    else:
        print(show(classic) + ("\n" + row("tailnet", headline(t)) if t else ""))
    return 0


def cmd_doctor(a, classic, human):
    """dragonctl doctor: classic is probes.diagnose() on macOS (else None); human renders it. -> exit code."""
    cfg = config_for(a)
    try:
        t, err = _optional(op_doctor, cfg) if classic is not None else (op_doctor(cfg), None)
    except TailnetError as e:
        if e.layer == "dragond":
            e.args = ("no tailnet doctor result: %s; the Classic app is not available on this host either" % e,)
        return _fail(e)
    m = merge_status(classic, t, err)
    if a.json:
        print(json.dumps(m, indent=1, ensure_ascii=False))
    elif classic is None:
        print(render_doctor(t))
    else:
        print(human(classic) + ("\n--- tailnet ---\n" + render_doctor(t) if t else ""))
    return 0
