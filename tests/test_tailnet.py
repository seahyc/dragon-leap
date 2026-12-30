"""Tailnet client tests: no network, no real sockets outside a temp dir. Run: python3 tests/test_tailnet.py"""

import contextlib
import http.server
import io
import json
import os
import shutil
import socket
import socketserver
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "lib"))

from dragonleap import cli, mcp, tailnet  # noqa: E402
from dragonleap.tailnet import TailnetError  # noqa: E402

STATUS = {"schema": 1, "product": "dragond", "version": "0.1.0", "state": "degraded", "health": "trouble",
          "detail": "the control plane does not answer", "failing_layer": "control", "suggested_fix": None,
          "self": {"hostname": "laptop", "ips": ["100.64.0.1"], "control_url": "https://plane.example.com"},
          "layers": [{"name": "engine", "ok": True, "skipped": False, "detail": "", "ms": None},
                     {"name": "control", "ok": False, "skipped": False, "detail": "timeout after 5 s", "ms": None},
                     {"name": "dns", "ok": True, "skipped": True, "detail": "", "ms": None}],
          "path": {"summary": "derp", "direct": 0, "derp": 2, "none": 0, "home_derp": "dl"},
          "peers": [{"name": "server", "ips": ["100.64.0.2"], "online": True, "path": "derp", "relay": "dl"}],
          "coexistence": {"foreign_tailscale": False}}
DEVICE = {"id": "7", "name": "server", "dns_name": "server.tail.example.com", "account": "alice", "ips": ["100.64.0.2"],
          "online": True, "last_seen": None, "tags": [], "routes": {"advertised": [], "approved": []}}
POLICY = {"groups": {"group:ops": ["alice"]}, "tag_owners": {}, "rules": [{"action": "accept", "src": ["group:ops"], "dst": [{"to": "*", "ports": "22"}], "proto": ""}]}


def tmpdir():
    base = "/tmp" if len(tempfile.gettempdir()) > 40 else tempfile.gettempdir()   # unix socket paths are short
    return tempfile.mkdtemp(prefix="dl", dir=base)


def write(path, text, mode):
    if os.path.exists(path):
        os.chmod(path, 0o600)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, mode)
    return str(path)


def raises(fn, layer=None, text=None):
    try:
        fn()
    except TailnetError as e:
        assert layer is None or e.layer == layer, (e.layer, str(e))
        assert text is None or text in str(e), str(e)
        return e
    raise AssertionError("expected TailnetError")


# ---------------------------------------------------------------- fakes

class Recorder:
    def __init__(self, routes):
        self.routes, self.log = routes, []

    def handle(self, method, path, headers, body):
        self.log.append((method, path, body, headers.get("Authorization")))
        fn = self.routes.get((method, path.split("?")[0]))
        if fn is None:
            for (m, pat), f in self.routes.items():   # {id} patterns
                if m == method and "{id}" in pat and path.split("?")[0].startswith(pat.split("{id}")[0]) and path.split("?")[0].endswith(pat.split("{id}")[1]):
                    fn = f
        if fn is None:
            return 404, {"error": {"code": "not_found", "message": "no such route"}}
        return fn(body, path)


def handler_for(rec):
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do(self):
            n = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(n)) if n else None
            code, out = rec.handle(self.command, self.path, self.headers, body)
            raw = json.dumps(out).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        do_GET = do_POST = do_PUT = do_DELETE = do
    return H


class UnixServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    address_family = socket.AF_UNIX
    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = "dragond", 0

    def get_request(self):
        conn, _ = self.socket.accept()
        return conn, ("local", 0)


@contextlib.contextmanager
def serve(server):
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()
    try:
        yield
    finally:
        server.shutdown()
        server.server_close()


def dragond_routes(state):
    def post_proposal(body, path):
        state["proposals"].append(dict(body, id=str(len(state["proposals"]) + 1), status="open"))
        return 201, state["proposals"][-1]
    return {
        ("GET", "/v1/status"): lambda b, p: (200, STATUS),
        ("GET", "/v1/doctor"): lambda b, p: (200, dict(STATUS, verdict="control plane unreachable", probes=[{"name": "control", "ok": False, "detail": "timeout"}])),
        ("GET", "/v1/netmap"): lambda b, p: (200, {"self": {"hostname": "laptop", "ips": ["100.64.0.1"]}, "peers": STATUS["peers"]}),
        ("POST", "/v1/ping"): lambda b, p: (200, {"ok": True, "path": "derp", "latency_ms": 41, "endpoint": "", "relay": "dl"}),
        ("POST", "/v1/up"): lambda b, p: (200, STATUS),
        ("POST", "/v1/down"): lambda b, p: (200, dict(STATUS, state="stopped", health="off")),
        ("POST", "/v1/exit"): lambda b, p: (200, {"ok": True}),
        ("POST", "/v1/proposals"): post_proposal,
        ("GET", "/v1/proposals"): lambda b, p: (200, {"proposals": state["proposals"]}),
        ("POST", "/v1/proposals/{id}/answer"): lambda b, p: (200, {"ok": True}),
    }


def plane_routes(state):
    def revoke(body, path):
        if not (body or {}).get("reason"):
            return 400, {"error": {"code": "reason_required", "message": "a reason is required"}}
        return 200, {"ok": True}

    def pairing(body, path):
        return 201, {"id": "3", "account": body.get("account", "alice"), "expires_at": "2026-12-18T10:10:00Z", "single_use": True, "tags": body["tags"],
                     "login_server": "https://plane.example.com", "key": "SECRETKEY123", "uri": "dragonleap://pair?server=x&key=SECRETKEY123",
                     "up_command": "dragonctl up --server https://plane.example.com --key-file KEYFILE"}

    def acl_proposal(body, path):
        state["acl_proposals"].append(body)
        return 201, {"id": "9", "status": "open"}
    return {
        ("GET", "/v1/devices"): lambda b, p: (200, {"devices": [DEVICE]}),
        ("GET", "/v1/devices/{id}"): lambda b, p: (200, DEVICE),
        ("DELETE", "/v1/devices/{id}"): revoke,
        ("POST", "/v1/pairings"): pairing,
        ("GET", "/v1/acl"): lambda b, p: (200, {"policy": POLICY, "rendered": {}, "updated_at": "2026-12-01T00:00:00Z", "updated_by": "admin"}),
        ("GET", "/v1/acl/proposals"): lambda b, p: (200, {"proposals": [{"id": "9", "by": "agent", "why": "w", "status": "open", "diff_summary": "+1 rule"}]}),
        ("POST", "/v1/acl/validate"): lambda b, p: (200, {"ok": bool(b["policy"].get("rules")), "errors": [] if b["policy"].get("rules") else ["no rules"]}),
        ("PUT", "/v1/acl"): lambda b, p: (200, {"ok": True}),
        ("POST", "/v1/acl/proposals"): acl_proposal,
        ("POST", "/v1/acl/proposals/{id}/approve"): lambda b, p: (200, {"ok": True}),
        ("GET", "/v1/derp-map"): lambda b, p: (200, {"Regions": {"900": {"RegionID": 900, "RegionCode": "dl", "RegionName": "Home", "Nodes": [{"HostName": "derp.example.com"}]}}}),
        ("GET", "/v1/audit"): lambda b, p: (200, {"events": [{"ts": "2026-12-18T00:00:00Z", "actor": "admin", "action": "acl.apply", "target": "acl", "reason": "r", "ok": True}]}),
        ("POST", "/v1/accounts"): lambda b, p: (201, {"name": b["name"]}),
        ("GET", "/v1/netmap"): lambda b, p: (200, {"base_domain": "tail.example.com", "generated_at": "x", "devices": [dict(DEVICE, accessible_from=["1"])]}),
    }


class Env:
    """A temp dir, a fake dragond on a unix socket, a fake plane on loopback, a 0600 token file."""

    def __enter__(self):
        self.dir = tmpdir()
        self.state = {"proposals": [], "acl_proposals": []}
        self.d = Recorder(dragond_routes(self.state))
        self.p = Recorder(plane_routes(self.state))
        self.sock = os.path.join(self.dir, "d.sock")
        self.dsrv = UnixServer(self.sock, handler_for(self.d))
        self.psrv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler_for(self.p))
        self.psrv.daemon_threads = True
        self.token = write(os.path.join(self.dir, "plane.token"), "TOKEN-abc\n", 0o600)
        self.base = ["--socket", self.sock, "--plane-url", "http://127.0.0.1:%d" % self.psrv.server_address[1], "--token-file", self.token]
        self.stack = contextlib.ExitStack()
        self.stack.enter_context(serve(self.dsrv))
        self.stack.enter_context(serve(self.psrv))
        return self

    def __exit__(self, *a):
        self.stack.close()
        shutil.rmtree(self.dir, ignore_errors=True)

    def run(self, *argv, stdin=None):
        """dragonctl <argv> in-process with the fakes' flags -> (exit code, stdout, stderr)."""
        out, err = io.StringIO(), io.StringIO()
        real_in = sys.stdin
        if stdin is not None:
            sys.stdin = io.StringIO(stdin)
        code = 0
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                try:
                    cli.main(list(argv) + self.base)
                except SystemExit as e:
                    code = e.code if isinstance(e.code, int) else 1
        finally:
            sys.stdin = real_in
        return code, out.getvalue(), err.getvalue()


# ---------------------------------------------------------------- TOML subset

def test_toml_reads_the_config_shape():
    d = tailnet.parse_toml('# c\n[plane]\nurl = "https://plane.example.com"  # trailing\ntoken_file = \'~/t\'\n\n[dragond]\nsocket = "/run/x.sock"\nn = 42\non = true\nlist = ["a", "b",]\nesc = "q\\"\\\\x"\n')
    assert d["plane"] == {"url": "https://plane.example.com", "token_file": "~/t"}
    assert d["dragond"] == {"socket": "/run/x.sock", "n": 42, "on": True, "list": ["a", "b"], "esc": 'q"\\x'}
    assert tailnet.parse_toml("") == {} and tailnet.parse_toml("top = 1\n") == {"top": 1}
    assert tailnet.parse_toml('[a.b]\nx = "1"\n') == {"a": {"b": {"x": "1"}}}
    assert tailnet.parse_toml('s = "has # hash"\n') == {"s": "has # hash"}


def test_toml_rejects_bad_syntax():
    for bad in ['[plane\nurl = "x"', 'url "x"', 'url = ', 'url = "unterminated', 'url = x', 'url = 1.5', 'url = "a" junk',
                'l = ["a"', 'l = [["a"]]', 'l = ["a" "b"]', '[[arr]]', '[p]\nk = 1\nk = 2', '[p]\n[p]', 'k = "\\q"', "k = 'x", '"quoted" = 1', 'k = tru']:
        try:
            tailnet.parse_toml(bad)
        except tailnet.TomlError as e:
            assert "line" in str(e)
        else:
            raise AssertionError("accepted: %r" % bad)


def test_toml_error_never_echoes_values():
    try:
        tailnet.parse_toml('token = "hunter2-SECRET" junk')
    except tailnet.TomlError as e:
        assert "SECRET" not in str(e)


# ---------------------------------------------------------------- config precedence

def test_config_precedence():
    d = tmpdir()
    try:
        user = write(os.path.join(d, "user.toml"), '[plane]\nurl = "https://user.example.com"\n[dragond]\nsocket = "/user.sock"\n', 0o644)
        system = write(os.path.join(d, "sys.toml"), '[plane]\nurl = "https://sys.example.com"\ntoken_file = "/sys.token"\n[dragond]\nsocket = "/sys.sock"\n', 0o644)
        none = os.path.join(d, "missing.toml")
        c = tailnet.load_config({}, {}, none, none)
        assert (c["plane_url"], c["socket"], c["token_file"]) == ("", tailnet.DEFAULT_SOCKET, tailnet.DEFAULT_TOKEN_FILE)
        assert c["source"]["socket"] == "default"
        c = tailnet.load_config({}, {}, none, system)
        assert (c["plane_url"], c["token_file"], c["socket"]) == ("https://sys.example.com", "/sys.token", "/sys.sock") and c["source"]["plane_url"] == "system"
        c = tailnet.load_config({}, {}, user, system)
        assert (c["plane_url"], c["token_file"], c["socket"]) == ("https://user.example.com", "/sys.token", "/user.sock")   # per key, user over system
        env = {"DRAGONLEAP_PLANE_URL": "https://env.example.com", "DRAGOND_SOCKET": "/env.sock", "DRAGONLEAP_PLANE_TOKEN_FILE": ""}
        c = tailnet.load_config({}, env, user, system)
        assert (c["plane_url"], c["socket"], c["token_file"]) == ("https://env.example.com", "/env.sock", "/sys.token") and c["source"]["plane_url"] == "env"
        c = tailnet.load_config({"plane_url": "https://flag.example.com", "socket": "/flag.sock"}, env, user, system)
        assert (c["plane_url"], c["socket"]) == ("https://flag.example.com", "/flag.sock") and c["source"]["socket"] == "flag"
        bad = write(os.path.join(d, "bad.toml"), "[plane\n", 0o644)
        raises(lambda: tailnet.load_config({}, {}, bad, none), "config", "line 1")
        wrong = write(os.path.join(d, "wrong.toml"), "[plane]\nurl = 5\n", 0o644)
        raises(lambda: tailnet.load_config({}, {}, wrong, none), "config", "must be a string")
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ---------------------------------------------------------------- secret files

def test_token_file_must_be_0600_and_yours():
    d = tmpdir()
    try:
        ok = write(os.path.join(d, "t"), "  tok \n", 0o600)
        assert tailnet.read_token({"token_file": ok}) == "tok"
        write(ok, "tok", 0o400)
        assert tailnet.read_token({"token_file": ok}) == "tok"
        for mode in (0o640, 0o604, 0o644, 0o660, 0o700):
            write(ok, "SEKRET9", mode)
            e = raises(lambda: tailnet.read_token({"token_file": ok}), "config", "must be 0600 or stricter")
            assert "chmod 600" in e.fix and "SEKRET9" not in str(e) + e.fix
        write(ok, "  \n", 0o600)
        raises(lambda: tailnet.read_token({"token_file": ok}), "config", "empty")
        raises(lambda: tailnet.read_token({"token_file": os.path.join(d, "nope")}), "config", "No such file")
        raises(lambda: tailnet.read_token({"token_file": d}), "config", "not a regular file")
        write(ok, "tok", 0o600)
        real = os.getuid
        os.getuid = lambda: real() + 1
        try:
            raises(lambda: tailnet.read_token({"token_file": ok}), "config", "not owned by you")
        finally:
            os.getuid = real
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_key_file_refuses_group_or_other_access_and_stdin_works():
    d = tmpdir()
    try:
        class A:
            key_file, key_stdin = None, False
        a = A()
        assert tailnet.read_key(a) is None
        a.key_file = write(os.path.join(d, "k"), "KEY1\n", 0o600)
        assert tailnet.read_key(a) == "KEY1"
        for mode in (0o640, 0o604, 0o644):
            write(a.key_file, "KEY1", mode)
            e = raises(lambda: tailnet.read_key(a), "config", "0600 or stricter")
            assert "KEY1" not in str(e)
        a.key_stdin = True
        raises(lambda: tailnet.read_key(a), "input", "not both")
        a.key_file = None
        real = sys.stdin
        sys.stdin = io.StringIO("KEY2\n")
        try:
            assert tailnet.read_key(a) == "KEY2"
            sys.stdin = io.StringIO("")
            raises(lambda: tailnet.read_key(a), "input", "nothing on stdin")
        finally:
            sys.stdin = real
    finally:
        shutil.rmtree(d, ignore_errors=True)


def test_plane_url_must_be_https_unless_loopback():
    raises(lambda: tailnet.plane_base({"plane_url": "http://plane.example.com"}), "config", "https")
    raises(lambda: tailnet.plane_base({"plane_url": ""}), "config", "no plane URL")
    assert tailnet.plane_base({"plane_url": "https://plane.example.com/"}) == "https://plane.example.com"
    assert tailnet.plane_base({"plane_url": "http://127.0.0.1:1"}) == "http://127.0.0.1:1"


# ---------------------------------------------------------------- status merge and rendering

def test_status_merge_classic_available_or_not():
    classic = {"engine": "none", "exit": "none", "active": "none", "health": "working", "detail": "", "sites": {}}
    assert tailnet.merge_status(classic, None) is classic                       # macOS, no dragond: untouched
    assert json.dumps(tailnet.merge_status(classic, None)) == json.dumps(classic)
    m = tailnet.merge_status(classic, STATUS)                                   # macOS with dragond: Classic + tailnet key
    assert m["tailnet"] is STATUS and m["health"] == "working" and m["engine"] == "none" and "failing_layer" not in m
    assert list(m)[:len(classic)] == list(classic)
    m = tailnet.merge_status(None, STATUS)                                      # Linux: tailnet is the result, hoisted
    assert m["failing_layer"] == "control" and m["health"] == "trouble" and m["path"]["summary"] == "derp" and m["tailnet"]["state"] == "degraded"
    assert tailnet.merge_status(None, None) is None
    assert tailnet.merge_status(classic, None, "denied")["tailnet_error"] == "denied"


def test_failing_layer_rendering_names_layer_and_fix():
    out = tailnet.render_status(STATUS)
    assert out.splitlines()[0] == "Degraded · trouble: the control plane does not answer"
    assert "failing: control (timeout after 5 s)" in out
    assert "fix:     the control plane is unreachable" in out                  # default fix for the layer
    assert "path:    derp (direct 0, relay 2, none 0), home relay dl" in out
    assert "peer:" not in out and "layer:" not in out
    full = tailnet.render_status(dict(STATUS, suggested_fix="check the plane"), full=True)
    assert "fix:     check the plane" in full and "layer:   FAIL control" in full and "layer:   skip dns" in full and "peer:    server" in full
    ok = tailnet.render_status(dict(STATUS, state="connected", health="working", failing_layer=None, detail="", path={"summary": "direct", "direct": 2, "derp": 0, "none": 0}))
    assert ok.startswith("Connected · working") and "failing" not in ok and "fix" not in ok
    assert "another Tailscale" in tailnet.render_status(dict(STATUS, coexistence={"foreign_tailscale": True}))
    assert "probe:   FAIL control timeout" in tailnet.render_doctor(dict(STATUS, probes=[{"name": "control", "ok": False, "detail": "timeout"}], verdict="v"))


def test_status_prints_tailnet_alone_on_linux_and_both_on_mac():
    with Env() as env:
        real = tailnet.classic_available
        try:
            tailnet.classic_available = lambda: False                          # Linux
            code, out, err = env.run("status", "--json")
            j = json.loads(out)
            assert code == 0 and j["failing_layer"] == "control" and j["health"] == "trouble" and j["path"]["summary"] == "derp" and j["tailnet"]["schema"] == 1
            code, out, err = env.run("status")
            assert code == 0 and "failing: control" in out and "fix:" in out
            code, out, err = env.run("doctor")
            assert code == 0 and "verdict: control plane unreachable" in out
            tailnet.classic_available = lambda: True                           # macOS
            real_status, real_diag = cli.core.status, cli.probes.diagnose
            classic = {"engine": "none", "exit": "none", "active": "none", "health": "working", "detail": "", "sites": {}}
            cli.core.status = lambda: dict(classic)
            try:
                code, out, err = env.run("status", "--json")
                j = json.loads(out)
                assert j["tailnet"]["failing_layer"] == "control" and j["health"] == "working" and "path" not in j
                assert {k: v for k, v in j.items() if k != "tailnet"} == classic
                code, out, err = env.run("status")
                assert out.splitlines()[0] == cli.show(classic) and "tailnet: Degraded" in out
                missing = ["--socket", os.path.join(env.dir, "none.sock")]       # no dragond: byte-identical to before
                out2 = io.StringIO()
                with contextlib.redirect_stdout(out2):
                    cli.main(["status", "--json"] + missing)
                assert out2.getvalue() == json.dumps(classic, ensure_ascii=False) + "\n"
            finally:
                cli.core.status, cli.probes.diagnose = real_status, real_diag
        finally:
            tailnet.classic_available = real


def test_status_with_nothing_available_fails_clearly():
    d = tmpdir()
    real = tailnet.classic_available
    tailnet.classic_available = lambda: False
    try:
        for extra in ([], ["--json"]):
            err = io.StringIO()
            code = 0
            with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                try:
                    cli.main(["status", "--socket", os.path.join(d, "no.sock")] + extra)
                except SystemExit as e:
                    code = e.code
            assert code == 1 and "dragond is not running" in err.getvalue() and "fix:" in err.getvalue() and "Traceback" not in err.getvalue()
    finally:
        tailnet.classic_available = real
        shutil.rmtree(d, ignore_errors=True)


# ---------------------------------------------------------------- verbs against the fakes

def test_dragond_verbs():
    with Env() as env:
        code, out, _ = env.run("ping", "server")
        assert code == 0 and out.strip() == "derp, 41 ms via relay dl", out
        assert env.d.log[-1][:3] == ("POST", "/v1/ping", {"peer": "server"})
        code, out, _ = env.run("netmap", "--json")
        assert json.loads(out)["peers"][0]["name"] == "server"
        assert "peer:    server" in env.run("netmap")[1]
        assert "reachable from 1" in env.run("netmap", "--plane")[1]
        code, out, _ = env.run("exit", "set", "server")
        assert code == 0 and env.d.log[-1][2] == {"peer": "server"}
        env.run("exit", "set", "none")
        assert env.d.log[-1][2] == {"peer": "none"}
        env.run("down")
        assert env.d.log[-1][:2] == ("POST", "/v1/down")


def test_up_takes_the_key_from_a_file_or_stdin_never_argv():
    with Env() as env:
        kf = write(os.path.join(env.dir, "k"), "PREAUTH-1\n", 0o600)
        code, out, _ = env.run("up", "--server", "https://plane.example.com", "--key-file", kf, "--hostname", "laptop", "--advertise-route", "192.0.2.0/24")
        body = env.d.log[-1][2]
        assert code == 0 and body["auth_key"] == "PREAUTH-1" and body["control_url"] == "https://plane.example.com" and body["advertise_routes"] == ["192.0.2.0/24"] and body["accept_dns"] is True
        assert "PREAUTH-1" not in out
        env.run("up", "--server", "https://plane.example.com", "--key-stdin", stdin="PREAUTH-2\n")
        assert env.d.log[-1][2]["auth_key"] == "PREAUTH-2"
        env.run("up")                                                           # already logged in: no key, no server
        assert "auth_key" not in env.d.log[-1][2]
        write(kf, "PREAUTH-1", 0o644)
        n = len(env.d.log)
        code, out, err = env.run("up", "--server", "https://plane.example.com", "--key-file", kf)
        assert code == 1 and "0600 or stricter" in err and "PREAUTH-1" not in err and len(env.d.log) == n
        code, _, err = env.run("up", "--key-stdin", stdin="K\n")
        assert code == 1 and "--server is required" in err


def test_pairing_writes_the_key_to_a_0600_file_and_never_prints_it():
    with Env() as env:
        out_file = os.path.join(env.dir, "pair.key")
        code, out, err = env.run("pair", "--account", "alice", "--ttl", "5m", "--tag", "tag:server", "--key-out", out_file)
        assert code == 0, err
        assert env.p.log[-1][:3] == ("POST", "/v1/pairings", {"ttl": "5m", "tags": ["tag:server"], "account": "alice"})
        assert env.p.log[-1][3] == "Bearer TOKEN-abc"
        assert open(out_file).read() == "SECRETKEY123\n" and oct(os.stat(out_file).st_mode & 0o777) == "0o600"
        assert "SECRETKEY123" not in out + err and out_file in out and "--key-file %s" % out_file in out
        code, out, _ = env.run("pair", "--key-out", os.path.join(env.dir, "p2.key"), "--json")
        j = json.loads(out)
        assert "key" not in j and "uri" not in j and j["key_file"].endswith("p2.key") and "SECRETKEY123" not in out
        code, out, err = env.run("pair", "--key-out", out_file)                 # never overwrite
        assert code == 1 and "cannot create key file" in err and open(out_file).read() == "SECRETKEY123\n"
        code, out, err = env.run("pair")                                        # no tty, no --key-out
        assert code == 1 and "refusing to print a pairing key to a pipe" in err and "SECRETKEY123" not in out + err
        assert tailnet.os.path.exists(out_file)


def test_device_revoke_needs_a_reason():
    with Env() as env:
        n = len(env.p.log)
        code, out, err = env.run("device", "revoke", "7")
        assert code == 2 and "--reason" in err and len(env.p.log) == n
        code, out, err = env.run("device", "revoke", "7", "--reason", "  ")
        assert code == 1 and "--reason is required" in err and len(env.p.log) == n
        code, out, err = env.run("device", "revoke", "7", "--reason", "lost laptop")
        assert code == 0 and env.p.log[-1][:3] == ("DELETE", "/v1/devices/7", {"reason": "lost laptop"}), env.p.log[-1]
        assert "leaves every netmap" in out
        assert "server" in env.run("device", "list")[1] and json.loads(env.run("device", "show", "7", "--json")[1])["id"] == "7"
        assert env.run("device", "list", "--account", "alice")[0] == 0 and env.p.log[-1][1] == "/v1/devices?account=alice"


def test_acl_verbs_and_propose_before_change():
    with Env() as env:
        pf = write(os.path.join(env.dir, "policy.json"), json.dumps(POLICY), 0o644)
        empty = write(os.path.join(env.dir, "empty.json"), json.dumps({"rules": []}), 0o644)
        assert "rule:    1 accept group:ops -> *:22" in env.run("acl", "show")[1]
        assert "policy is valid" in env.run("acl", "validate", pf)[1]
        code, out, _ = env.run("acl", "validate", empty)
        assert code == 1 and "NOT valid" in out and "no rules" in out
        code, out, _ = env.run("acl", "propose", pf, "--why", "ops needs ssh", "--by", "bot")
        assert code == 0 and env.p.log[-1][:2] == ("POST", "/v1/acl/proposals") and env.p.log[-1][2] == {"policy": POLICY, "why": "ops needs ssh", "by": "bot"}
        assert not [r for r in env.p.log if r[0] == "PUT"], "proposing must not apply"
        assert "dragonctl approve --acl 9" in out
        assert env.run("acl", "propose", pf)[0] == 2                              # --why is required
        assert env.run("acl", "apply", pf)[0] == 2                                # --reason is required
        assert env.run("acl", "apply", pf, "--reason", "approved by the owner")[0] == 0 and env.p.log[-1][0] == "PUT" and env.p.log[-1][2]["reason"] == "approved by the owner"
        wrapped = write(os.path.join(env.dir, "wrapped.json"), json.dumps({"policy": POLICY, "rendered": {}}), 0o644)
        env.run("acl", "validate", wrapped)
        assert env.p.log[-1][2] == {"policy": POLICY}                            # `acl show --json` output is accepted
        junk = write(os.path.join(env.dir, "junk.json"), "{nope", 0o644)
        assert "not valid JSON" in env.run("acl", "validate", junk)[2]
        assert "open" in env.run("acl", "proposals")[1]
        code, out, err = env.run("approve", "9", "--acl")                         # applying an ACL needs a reason
        assert code == 1 and "--reason" in err
        assert env.run("approve", "9", "--acl", "--reason", "ok")[0] == 0 and env.p.log[-1][:2] == ("POST", "/v1/acl/proposals/9/approve")


def test_exit_and_routes_proposals_then_the_users_decision():
    with Env() as env:
        code, out, _ = env.run("exit", "propose", "server", "--why", "closer to the office")
        assert code == 0 and env.d.log[-1][2] == {"kind": "exit", "value": "server", "why": "closer to the office", "by": "agent"}
        assert not [r for r in env.d.log if r[1] == "/v1/exit"], "proposing must not change the exit"
        code, out, _ = env.run("routes", "propose", "192.0.2.0/24", "--why", "printer subnet", "--by", "bot")
        assert code == 0 and env.d.log[-1][2] == {"kind": "routes", "value": "192.0.2.0/24", "why": "printer subnet", "by": "bot"}
        code, _, err = env.run("routes", "propose", "not-a-cidr", "--why", "x")
        assert code == 1 and "not an IPv4/IPv6 range" in err
        assert env.run("routes", "propose", "192.0.2.0/24")[0] == 1                # --why is needed
        assert env.run("exit", "propose", "server")[0] == 2
        out = env.run("proposals")[1]
        assert "exit server" in out and "routes 192.0.2.0/24" in out
        assert env.run("approve", "1")[0] == 0 and env.d.log[-1][:3] == ("POST", "/v1/proposals/1/answer", {"answer": "yes"})
        assert env.run("reject", "2")[0] == 0 and env.d.log[-1][2] == {"answer": "no"}
        env.d.routes[("POST", "/v1/proposals/{id}/answer")] = lambda b, p: (404, {"error": {"code": "not_found", "message": "no such proposal"}})
        code, _, err = env.run("approve", "nope")                                 # unknown id: hint at --acl
        assert code == 1 and "--acl" in err


def test_remaining_plane_verbs():
    with Env() as env:
        assert "900" in env.run("derp-map")[1] and "derp.example.com" in env.run("derp-map")[1]
        assert "acl.apply" in env.run("audit", "--limit", "5")[1] and env.p.log[-1][1] == "/v1/audit?limit=5"
        assert env.run("account", "create", "alice")[0] == 0 and env.p.log[-1][2] == {"name": "alice"}
        code, _, err = env.run("account", "create", "Bad_Name")
        assert code == 1 and "account names" in err
        assert json.loads(env.run("derp-map", "--json")[1])["Regions"]["900"]["RegionCode"] == "dl"


def test_errors_name_the_layer_and_the_fix():
    with Env() as env:
        env.base = ["--socket", env.sock, "--plane-url", env.base[3], "--token-file", write(os.path.join(env.dir, "bad.token"), "t", 0o644)]
        code, _, err = env.run("device", "list")
        assert code == 1 and err.startswith("error (config):") and "fix:     chmod 600" in err
        env.base[5] = env.token
        env.p.routes[("GET", "/v1/devices")] = lambda b, p: (403, {"error": {"code": "forbidden", "message": "missing scope devices:read"}})
        code, _, err = env.run("device", "list")
        assert code == 1 and "error (plane): plane: missing scope devices:read (forbidden, HTTP 403)" in err and "TOKEN-abc" not in err and "lacks the scope" in err
        env.p.routes[("GET", "/v1/devices")] = lambda b, p: (401, {"error": {"code": "unauthorized", "message": "bad token"}})
        assert "rejected the token" in env.run("device", "list")[2]
        env.base[1] = os.path.join(env.dir, "gone.sock")
        code, _, err = env.run("ping", "x")
        assert code == 1 and "error (dragond): dragond is not running" in err and "fix:" in err
        env.base[3] = "http://127.0.0.1:1"
        code, _, err = env.run("audit")
        assert code == 1 and "cannot reach the plane" in err and "TOKEN-abc" not in err


# ---------------------------------------------------------------- MCP

def test_mcp_lists_reads_and_proposals_but_never_decisions():
    names = [t["name"] for t in mcp.TOOLS]
    for n in ("tailnet_status", "tailnet_doctor", "tailnet_netmap", "tailnet_ping", "tailnet_devices", "acl_get", "derp_map", "exit_propose", "routes_propose", "acl_propose"):
        assert n in names, n
    for n in names:
        for bad in ("approve", "reject", "revoke", "apply", "answer"):
            assert bad not in n, n
        assert n not in ("up", "down", "logout", "pair", "account_create", "exit_set"), n
    assert len(names) == len(set(names))
    assert set(mcp.TAILNET_TOOLS) <= set(names)
    for n in mcp.TAILNET_TOOLS:
        t = [x for x in mcp.TOOLS if x["name"] == n][0]
        assert len(t["description"]) > 40 and t["inputSchema"]["type"] == "object"
    listed = mcp.handle({"method": "tools/list", "id": 1})["tools"]
    assert [t["name"] for t in listed] == names


def test_mcp_tools_drive_the_fakes():
    with Env() as env:
        real = tailnet.load_config
        flags = {"socket": env.sock, "plane_url": env.base[3], "token_file": env.token}
        tailnet.load_config = lambda: real(flags, {}, "/nonexistent/u.toml", "/nonexistent/s.toml")
        try:
            def call(name, **args):
                r = mcp.handle({"method": "tools/call", "id": 1, "params": {"name": name, "arguments": args}})
                return r.get("isError"), json.loads(r["content"][0]["text"]) if not r.get("isError") else r["content"][0]["text"]
            err, r = call("tailnet_status")
            assert not err and r["failing_layer"] == "control"
            assert not call("tailnet_doctor")[0] and not call("tailnet_ping", peer="server")[0]
            assert call("tailnet_netmap")[1]["peers"] and call("tailnet_netmap", source="plane")[1]["base_domain"] == "tail.example.com"
            assert call("tailnet_devices", account="alice")[1]["devices"][0]["id"] == "7"
            acl = call("acl_get")[1]
            assert acl["policy"]["rules"] and acl["proposals"][0]["id"] == "9"
            assert call("derp_map")[1]["Regions"]
            assert not call("exit_propose", peer="server", why="w")[0] and env.d.log[-1][2]["kind"] == "exit"
            assert not call("routes_propose", cidr="192.0.2.0/24", why="w", by="bot")[0] and env.d.log[-1][2]["by"] == "bot"
            assert not call("acl_propose", policy=POLICY, why="w")[0] and env.p.log[-1][:2] == ("POST", "/v1/acl/proposals")
            assert not [r for r in env.p.log if r[0] in ("PUT", "DELETE")] and not [r for r in env.d.log if r[1] in ("/v1/exit", "/v1/up", "/v1/down")]
            err, text = call("acl_propose", policy=POLICY, why=" ")
            assert err and "--why is required" in text
            err, text = call("routes_propose", cidr="bogus", why="w")
            assert err and "layer: input" in text
            err, text = call("approve", id="1")
            assert err and "unknown tool" in text
        finally:
            tailnet.load_config = real


def test_scripts_and_usage():
    import subprocess
    assert subprocess.run(["bash", "-n", str(ROOT / "bin/dragonctl")]).returncode == 0
    out = subprocess.run(["bash", str(ROOT / "bin/dragonctl")], capture_output=True, text=True).stdout
    for verb in ("netmap", "ping", "up --server", "device revoke", "acl apply", "exit propose", "routes propose", "approve|reject", "dragonctl forward", "dragonctl mcp"):
        assert verb in out, verb
    src = (ROOT / "bin/dragonctl").read_text()
    case = [l for l in src.splitlines() if l.startswith("  ") and "|status|" in l][0]
    for verb in tailnet.VERBS:
        assert verb in case.split(")")[0].split("|"), verb
    assert "derp-map" in case and "doctor)" in src


def _fake_socks(reply=0):
    """A one-shot SOCKS5 proxy that records the requested target, then echoes the tunnel."""
    import asyncio
    seen = {}

    async def handle(r, w):
        assert await r.readexactly(3) == b"\x05\x01\x00"
        w.write(b"\x05\x00")
        head = await r.readexactly(5)
        host = (await r.readexactly(head[4])).decode()
        port = int.from_bytes(await r.readexactly(2), "big")
        seen["target"] = (head[3], host, port)
        w.write(b"\x05" + bytes([reply]) + b"\x00\x01\x00\x00\x00\x00\x00\x00")
        if reply:
            w.close(); return
        while True:
            d = await r.read(4096)
            if not d:
                break
            w.write(d.upper()); await w.drain()
        w.close()
    return handle, seen


def test_forward_tunnels_to_a_fixed_target():
    import asyncio
    from dragonleap import forward

    async def go():
        handle, seen = _fake_socks()
        proxy = await asyncio.start_server(handle, "127.0.0.1", 0)
        pport = proxy.sockets[0].getsockname()[1]
        f = forward.Forwarder("127.0.0.1:0", "home-pi.dragon.internal:8123", "127.0.0.1:%d" % pport)
        port = await f.start()
        r, w = await asyncio.open_connection("127.0.0.1", port)
        w.write(b"hello"); await w.drain()
        assert await asyncio.wait_for(r.readexactly(5), 5) == b"HELLO"
        w.close()
        assert seen["target"] == (3, "home-pi.dragon.internal", 8123)   # sent as a name, resolved by the engine
        f.server.close(); proxy.close()
    asyncio.run(go())


def test_forward_direct_relays_to_a_local_service_without_socks():
    import asyncio
    from dragonleap import forward

    async def go():
        async def echo(r, w):
            w.write((await r.read(100)).upper()); await w.drain(); w.close()
        svc = await asyncio.start_server(echo, "127.0.0.1", 0)
        f = forward.Forwarder("127.0.0.1:0", "127.0.0.1:%d" % svc.sockets[0].getsockname()[1], socks="127.0.0.1:1", direct=True)
        port = await f.start()   # the SOCKS proxy at 127.0.0.1:1 does not exist: direct must not touch it
        r, w = await asyncio.open_connection("127.0.0.1", port)
        w.write(b"approve"); await w.drain()
        assert await asyncio.wait_for(r.read(), 5) == b"APPROVE"
        f.server.close(); svc.close()
    asyncio.run(go())


def test_forward_refused_target_closes_the_client_and_keeps_serving():
    import asyncio
    from dragonleap import forward

    async def go():
        handle, _ = _fake_socks(reply=5)
        proxy = await asyncio.start_server(handle, "127.0.0.1", 0)
        logs = []
        f = forward.Forwarder("127.0.0.1:0", "peer:80", "127.0.0.1:%d" % proxy.sockets[0].getsockname()[1], log=logs.append)
        port = await f.start()
        for _ in range(2):   # a refusal must not kill the listener
            r, w = await asyncio.open_connection("127.0.0.1", port)
            assert await asyncio.wait_for(r.read(), 5) == b""
            w.close()
        assert logs and "connection refused" in logs[0]
        f.server.close(); proxy.close()
    asyncio.run(go())


def test_forward_runs_without_any_config_or_home_directory():
    import subprocess
    env = {"PATH": os.environ.get("PATH", ""), "PYTHONPATH": str(ROOT / "lib")}   # no HOME: a service account may have none
    r = subprocess.run([sys.executable, "-m", "dragonleap.cli", "forward", "0.0.0.0:1", "peer:80"], env=env, capture_output=True, text=True, timeout=20)
    assert r.returncode == 1 and "refusing to listen" in r.stderr and "Traceback" not in r.stderr, r.stderr


def test_forward_refuses_non_loopback_and_bad_addresses():
    from dragonleap import forward
    for listen in ("0.0.0.0:8123", "192.168.1.5:8123", "[::]:8123"):
        try:
            forward.Forwarder(listen, "peer:80")
            assert False, listen
        except forward.ForwardError as e:
            assert "refusing" in str(e)
    forward.Forwarder("0.0.0.0:8123", "peer:80", allow_nonloopback=True)
    forward.Forwarder("[::1]:8123", "peer:80")
    for bad in ("nope", "host:", "host:0", "host:99999", ":80"):
        try:
            forward.Forwarder("127.0.0.1:1", bad)
            assert False, bad
        except forward.ForwardError:
            pass


if __name__ == "__main__":
    failed = 0
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            try:
                fn(); print("ok  ", name)
            except Exception as e:
                import traceback
                failed += 1; print("FAIL", name, repr(e)); traceback.print_exc()
    sys.exit(1 if failed else 0)
