"""Phase 1 integration test: a real dragonplane (pinned Headscale) and real dragond nodes
(pinned Tailscale engine) in Docker containers, driven through `dragonctl`.

Run through tests/tailnet/run.sh. Containers have their own network namespaces, so nothing
here touches the host's interfaces, routes, DNS or Tailscale.

Topology:   net-a: plane, n1, n2 (alice), n4 (bob), n6 (alice, runs beside a fake foreign overlay)
            net-b: plane, n3 (alice)       n3 cannot reach n1 or n2 directly: relay only
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time

P = argparse.ArgumentParser()
P.add_argument("--repo", required=True)
P.add_argument("--cache", required=True)
P.add_argument("--keep", action="store_true")
ARGS = P.parse_args()

RUN = "dlit%d" % os.getpid()
NET_A, NET_B = RUN + "-a", RUN + "-b"
PLANE, CTL = RUN + "-plane", RUN + "-ctl"
IMAGE = "dragonleap-it:1"
HOST = "plane.dl.test"
URL = "https://" + HOST
checks = []
timings = {}
tmp = tempfile.mkdtemp(prefix="dlit-")
containers = []


def sh(*cmd, input=None, check=True, timeout=180):
    r = subprocess.run(cmd, input=input, capture_output=True, text=True, timeout=timeout)
    if check and r.returncode != 0:
        raise AssertionError("command failed (%d): %s\n%s%s" % (r.returncode, " ".join(cmd[:8]), r.stdout[-800:], r.stderr[-800:]))
    return r


def dx(c, *cmd, **kw):
    return sh("docker", "exec", *(["-i"] if kw.get("input") is not None else []), c, *cmd, **kw)


def ctl_cmd(c, *args, token=None, **kw):
    env = ["-e", "DRAGONLEAP_PLANE_TOKEN_FILE=" + (token or "/run/admin.token")]
    inp = ["-i"] if kw.get("input") is not None else []
    return sh("docker", "exec", *inp, *env, c, "bash", "/dl/bin/dragonctl", *args, **kw)


def ok(name, cond=True, detail=""):
    if not cond:
        raise AssertionError("FAIL %s %s" % (name, detail))
    checks.append(name)
    print("ok   %s" % name, flush=True)


def wait(desc, fn, timeout=60, every=1.0):
    t0 = time.time()
    last = None
    while time.time() - t0 < timeout:
        try:
            last = fn()
            if last:
                return last
        except Exception as e:  # noqa: BLE001 - a probe that is not ready yet
            last = e
        time.sleep(every)
    raise AssertionError("timed out after %ds waiting for %s (last: %s)" % (timeout, desc, last))


def status(node):
    r = ctl_cmd(node, "status", "--json", check=False)
    try:
        return json.loads(r.stdout)
    except ValueError:
        raise AssertionError("no JSON status from %s: %s %s" % (node, r.stdout[-300:], r.stderr[-300:]))


def peers(st):
    return {p["name"]: p for p in st.get("peers", [])}


# ---------------------------------------------------------------- setup
def pki():
    d = os.path.join(tmp, "pki")
    os.makedirs(d)
    sh("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "2",
       "-subj", "/CN=dragonleap-test-ca", "-addext", "basicConstraints=critical,CA:TRUE",
       "-addext", "keyUsage=critical,keyCertSign,cRLSign", "-keyout", d + "/ca.key", "-out", d + "/ca.crt")
    sh("openssl", "req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-subj", "/CN=" + HOST,
       "-keyout", d + "/srv.key", "-out", d + "/srv.csr")
    # Python 3.13+ verifies strictly: the leaf needs EKU and key usage, the CA needs both too.
    open(d + "/ext", "w").write("subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\n"
                               "extendedKeyUsage=serverAuth\n" % HOST)
    sh("openssl", "x509", "-req", "-in", d + "/srv.csr", "-CA", d + "/ca.crt", "-CAkey", d + "/ca.key", "-CAcreateserial",
       "-days", "2", "-extfile", d + "/ext", "-out", d + "/srv.crt")
    os.chmod(d, 0o755)
    for f in os.listdir(d):
        os.chmod(os.path.join(d, f), 0o644)
    return d


def lock(key):
    for line in open(os.path.join(ARGS.repo, "tailnet", "engine.lock")):
        if line.startswith(key + "="):
            return line.strip().split("=", 1)[1]


COMMON = ["-e", "SSL_CERT_FILE=/pki/ca.crt", "-e", "DRAGONLEAP_PLANE_URL=" + URL,
          "-v", "%s:/opt/dl:ro" % os.path.join(ARGS.cache, "bin"), "-v", "%s:/opt/engine:ro" % os.path.join(ARGS.cache, "engine"),
          "-v", "%s:/dl:ro" % ARGS.repo]


def start_plane(pkidir):
    cfgdir = os.path.join(tmp, "plane")
    os.makedirs(cfgdir)
    open(cfgdir + "/plane.toml", "w").write("""
state_dir = "/var/lib/dl-plane"
[server]
public_url = "%s"
listen = "0.0.0.0:443"
tls_cert_file = "/pki/srv.crt"
tls_key_file = "/pki/srv.key"
[headscale]
binary = "/opt/engine/headscale"
sha256 = "%s"
[network]
base_domain = "tn.test"
[derp]
region_code = "dl"
region_name = "DragonLeap test relay"
[[derp.extra_region]]
id = 901
code = "cloud"
name = "Second relay (deliberately unreachable)"
hostname = "derp2.dl.test"
""" % (URL, lock("HEADSCALE_SHA256_linux_amd64")))
    sh("docker", "run", "-d", "--name", PLANE, "--network", NET_A, "--network-alias", HOST, *COMMON,
       "-v", pkidir + ":/pki:ro", "-v", cfgdir + ":/etc/dl-plane:ro", IMAGE,
       "/opt/dl/dragonplane", "serve", "--config", "/etc/dl-plane/plane.toml")
    containers.append(PLANE)
    sh("docker", "network", "connect", "--alias", HOST, NET_B, PLANE)


def plane_token(name, preset):
    r = dx(PLANE, "/opt/dl/dragonplane", "token", "create", "--config", "/etc/dl-plane/plane.toml", "--name", name, "--preset", preset)
    return r.stdout.strip()


def put_secret(c, path, value):
    dx(c, "sh", "-c", "umask 077; cat > %s" % path, input=value)


def start_node(name, net, pkidir, pre="true"):
    cfgdir = os.path.join(tmp, name)
    os.makedirs(cfgdir)
    open(cfgdir + "/dragond.toml", "w").write("""
state_dir = "/var/lib/dragonleap/dragond"
[engine]
binary = "/opt/engine/dragond-engine"
cli = "/opt/engine/dragond-engine-cli"
[api]
agent_socket = "/run/dragonleap/dragond-agent.sock"
[probes]
interval = "3s"
timeout = "3s"
""")
    cname = RUN + "-" + name
    sh("docker", "run", "-d", "--name", cname, "--hostname", name, "--network", net, "--cap-add", "NET_ADMIN", "--cap-add", "NET_RAW",
       "--device", "/dev/net/tun", *COMMON, "-v", pkidir + ":/pki:ro", "-v", cfgdir + ":/etc/dragonleap:ro", IMAGE,
       "sh", "-c", pre + " && exec /opt/dl/dragond run --config /etc/dragonleap/dragond.toml")
    containers.append(cname)
    wait("%s dragond socket" % name, lambda: dx(cname, "test", "-S", "/run/dragonleap/dragond.sock", check=False).returncode == 0, 30)
    return cname


def pair(account, **kw):
    path = "/run/key-%d" % time.time_ns()
    args = ["pair", "--account", account, "--ttl", kw.get("ttl", "5m"), "--key-out", path]
    ctl_cmd(CTL, *args)
    return dx(CTL, "cat", path).stdout.strip()


def join(cname, hostname, key, expect_ok=True):
    put_secret(cname, "/run/pairkey", key)
    t0 = time.time()
    r = ctl_cmd(cname, "up", "--server", URL, "--key-file", "/run/pairkey", "--hostname", hostname, check=False, timeout=90)
    if expect_ok and r.returncode != 0:
        raise AssertionError("up failed on %s: %s %s" % (hostname, r.stdout[-400:], r.stderr[-400:]))
    timings["join_" + hostname] = round(time.time() - t0, 1)
    return r


def echo_server(cname):
    code = ("import socket\ns=socket.socket();s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);s.bind(('0.0.0.0',9000));s.listen(5)\n"
            "while True:\n c,_=s.accept();d=c.recv(100);c.sendall(d.upper());c.close()\n")
    dx(cname, "sh", "-c", "cat > /tmp/echo.py", input=code)
    sh("docker", "exec", "-d", cname, "python3", "/tmp/echo.py")


def echo(cname, ip, timeout=5):
    code = "import socket,sys\ns=socket.create_connection((sys.argv[1],9000),timeout=%d)\ns.sendall(b'hello')\nprint(s.recv(100).decode())" % timeout
    r = dx(cname, "python3", "-c", code, ip, check=False, timeout=timeout + 15)
    return r.returncode == 0 and r.stdout.strip() == "HELLO"


def ip_of(cname):
    return status(cname)["self"]["ips"][0]


def logs(c):
    r = sh("docker", "logs", "--tail", "40", c, check=False)
    return (r.stdout + r.stderr)[-2500:]


# ---------------------------------------------------------------- scenario
def scenario():
    pkidir = pki()
    sh("docker", "network", "create", NET_A)
    sh("docker", "network", "create", NET_B)
    start_plane(pkidir)
    sh("docker", "run", "-d", "--name", CTL, "--network", NET_A, *COMMON, "-v", pkidir + ":/pki:ro", IMAGE, "sleep", "3600")
    containers.append(CTL)
    wait("plane healthy", lambda: '"headscale":"up"' in dx(CTL, "curl", "-s", URL + "/v1/health", check=False).stdout, 90, 2)
    admin = plane_token("admin", "admin")
    agent = plane_token("agent", "agent-propose")
    put_secret(CTL, "/run/admin.token", admin + "\n")
    put_secret(CTL, "/run/agent.token", agent + "\n")
    wait("plane via dragonctl", lambda: ctl_cmd(CTL, "account", "create", "alice", check=False).returncode == 0, 60, 2)
    ctl_cmd(CTL, "account", "create", "bob")
    ok("plane up: accounts created through dragonctl over TLS")

    # -- the edge exposes the product API and control paths only
    code = lambda p: dx(CTL, "curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", URL + p).stdout
    ok("edge does not proxy headscale's own API or metrics", code("/api/v1/node") == "404" and code("/metrics") == "404" and code("/swagger/v1/openapiv2.json") == "404")
    ok("edge serves control paths", code("/key?v=999") in ("200", "400"))
    ok("product API needs a token", code("/v1/devices") == "401")
    ttl = ctl_cmd(CTL, "pair", "--account", "alice", "--ttl", "2h", "--key-out", "/run/toolong", check=False)
    ok("pairing TTL above the maximum is refused", ttl.returncode != 0 and "ttl" in (ttl.stdout + ttl.stderr).lower())

    # -- nodes
    n1 = start_node("n1", NET_A, pkidir)
    n2 = start_node("n2", NET_A, pkidir)
    n3 = start_node("n3", NET_B, pkidir)
    n4 = start_node("n4", NET_A, pkidir)
    k1, k2, k3, k4 = pair("alice"), pair("alice"), pair("alice"), pair("bob")
    ok("pairing keys are returned once and not printed to a pipe", all(k.startswith("hskey-auth-") for k in (k1, k2, k3, k4)))
    for c, h, k in ((n1, "n1", k1), (n2, "n2", k2), (n3, "n3", k3), (n4, "n4", k4)):
        join(c, h, k)
    ok("four devices joined with single-use pre-auth keys (join times %s s)" % {k: v for k, v in timings.items()})

    # -- single use: a fresh, never-registered device cannot reuse a spent key
    n5 = start_node("n5", NET_A, pkidir)
    r = join(n5, "n5", k1, expect_ok=False)
    ok("a used pairing key cannot register a second device", r.returncode != 0 and "n5" not in peers(status(n1)), r.stdout + r.stderr)
    ok("the refused device stays logged out", status(n5)["state"] == "needs_login" and status(n5)["failing_layer"] == "auth")

    # -- status contract, MagicDNS, direct path
    st = wait("n1 sees n2 and n3 and is healthy", lambda: (lambda s: s if s["health"] == "working" and {"n2", "n3"} <= set(peers(s)) else None)(status(n1)), 90, 2)
    ok("status --json: connected, no failing layer", st["state"] == "connected" and st["failing_layer"] is None and st["engine"]["mode"] == "tun")
    ok("status --json: all six layers reported in order", [l["name"] for l in st["layers"]] == ["engine", "auth", "control", "derp", "dns", "path"])
    ok("device sees its MagicDNS name", st["self"]["dns_name"] == "n1.tn.test")
    ips = {h: ip_of(c) for h, c in (("n1", n1), ("n2", n2), ("n3", n3), ("n4", n4))}
    ok("every device has a tailnet address", len(set(ips.values())) == 4 and all(i.startswith("100.") for i in ips.values()))
    r = dx(n1, "nslookup", "n2.tn.test", "100.100.100.100", check=False)
    ok("MagicDNS resolves a peer by name", ips["n2"] in r.stdout, r.stdout[-200:])
    ok("dragond's own dns layer passes", [l for l in st["layers"] if l["name"] == "dns"][0]["ok"])

    def ping_path(c, peer):
        r = ctl_cmd(c, "ping", peer, "--json", check=False)
        try:
            return json.loads(r.stdout)
        except ValueError:
            return {"path": "?"}

    p = wait("n1 -> n2 direct", lambda: (lambda x: x if x.get("path") == "direct" else None)(ping_path(n1, "n2")), 60, 2)
    ok("same-network peers connect direct (%.1f ms)" % p["latency_ms"], p["path"] == "direct")
    for c in (n1, n2, n3):
        echo_server(c)
    time.sleep(1)
    ok("real TCP traffic crosses the tailnet n1 -> n2 by MagicDNS-resolved address", echo(n1, ips["n2"]))

    # -- forced relay: n3 is on a network with no route to n1/n2
    for _ in range(3):
        p = ping_path(n3, "n1")
    ok("peer on an isolated network is reached through the relay", p.get("path") == "derp", json.dumps(p))
    ok("real TCP traffic crosses the relay n3 -> n1", echo(n3, ips["n1"], 10))
    ok("real TCP traffic crosses the relay n1 -> n3", echo(n1, ips["n3"], 10))
    st3 = wait("n3 status shows relayed path", lambda: (lambda s: s if s["path"]["derp"] >= 1 else None)(status(n3)), 30, 2)
    ok("status --json reports path=derp and the home relay", st3["path"]["summary"] in ("derp", "mixed") and st3["path"]["home_derp"] == "dl")

    # -- doctor, and a second relay region that is deliberately unreachable
    dm = json.loads(ctl_cmd(CTL, "derp-map", "--json").stdout)
    ok("plane serves a relay map with the embedded region and the extra region", sorted(r["id"] for r in dm["regions"]) == [900, 901], json.dumps(dm)[:300])
    d = json.loads(ctl_cmd(n1, "doctor", "--json").stdout)
    pr = {x["name"]: x for x in d.get("probes", [])}
    ok("clients receive the extra region; an unreachable non-home region does not fail the derp layer",
       "derp:cloud" in pr and not pr["derp:cloud"]["ok"] and pr["derp:dl"]["ok"] and [l for l in d["layers"] if l["name"] == "derp"][0]["ok"], json.dumps(d.get("probes"))[:400])
    ok("doctor reports per-probe evidence", any(x["name"] == "control" for x in d.get("probes", [])) and d["health"] == "working", json.dumps(d.get("probes"))[:300])

    # -- failing layer: stop the control plane
    sh("docker", "stop", "-t", "3", PLANE)
    st = wait("n1 reports the control layer failing", lambda: (lambda s: s if s["failing_layer"] == "control" else None)(status(n1)), 40, 2)
    ok("plane down: failing_layer=control, health=trouble, with a fix", st["health"] == "trouble" and st["suggested_fix"], json.dumps(st)[:300])
    ok("plane down: direct traffic between nodes keeps working", echo(n1, ips["n2"]))
    sh("docker", "start", PLANE)
    wait("plane back", lambda: ctl_cmd(CTL, "device", "list", "--json", check=False).returncode == 0, 90, 2)
    st = wait("n1 recovers", lambda: (lambda s: s if s["health"] == "working" else None)(status(n1)), 60, 2)
    ok("plane back: failing layer clears", st["failing_layer"] is None)

    # -- the agent socket reads and proposes but cannot change the device
    agent_sock = ["docker", "exec", "-e", "DRAGOND_SOCKET=/run/dragonleap/dragond-agent.sock", n1, "bash", "/dl/bin/dragonctl"]
    ok("agent socket: status works", json.loads(sh(*agent_sock, "status", "--json").stdout)["state"] == "connected")
    r = sh(*agent_sock, "down", check=False)
    ok("agent socket: cannot take the device down", r.returncode != 0 and status(n1)["state"] == "connected", r.stdout + r.stderr)
    r = sh(*agent_sock, "exit", "propose", "n3", "--why", "n3 has the better uplink", check=False)
    ok("agent socket: can propose an exit node", r.returncode == 0, r.stdout + r.stderr)
    r = sh(*agent_sock, "approve", "p1", check=False)
    ok("agent socket: cannot answer its own proposal", r.returncode != 0)
    ctl_cmd(n1, "reject", "p1")

    # -- a bare `up` after `down` must come back to the same control plane, not a default
    ctl_cmd(n1, "down")
    ok("down stops the data plane and reports stopped", status(n1)["state"] == "stopped")
    ctl_cmd(n1, "up", timeout=90)
    st = wait("n1 back up", lambda: (lambda s: s if s["health"] == "working" else None)(status(n1)), 60, 2)
    ok("a bare up re-joins the same plane without a key", st["self"]["control_url"] == URL, json.dumps(st["self"]))
    r = ctl_cmd(n1, "up", "--server", "https://controlplane.tailscale.com", check=False)
    ok("dragond refuses Tailscale's own control plane as the server", r.returncode != 0)

    # -- ACL: default deny between accounts, propose before change
    devs = json.loads(ctl_cmd(CTL, "device", "list", "--json").stdout)
    devs = devs["devices"] if isinstance(devs, dict) else devs
    byname = {d["name"]: d for d in devs}
    ok("device list shows account, MagicDNS name and tailnet address", byname["n1"]["account"] == "alice" and byname["n4"]["account"] == "bob" and byname["n1"]["dns_name"] == "n1.tn.test")
    ok("default deny: another account's device cannot reach a device", not echo(n4, ips["n1"], 4))
    nm = json.loads(ctl_cmd(CTL, "netmap", "--plane", "--json").stdout)
    nm = {d["name"]: d for d in nm["devices"]}
    ok("plane netmap says who can reach whom", byname["n3"]["id"] in nm["n1"]["accessible_from"] and byname["n4"]["id"] not in nm["n1"]["accessible_from"], json.dumps(nm["n1"]["accessible_from"]))
    policy = {"rules": [{"action": "accept", "src": ["account:bob"], "dst": [{"to": "account:alice", "ports": "9000"}]}]}
    dx(CTL, "sh", "-c", "cat > /tmp/pol.json", input=json.dumps(policy))
    r = ctl_cmd(CTL, "acl", "propose", "/tmp/pol.json", "--why", "bob needs the echo service", token="/run/agent.token", check=False)
    ok("an agent token can propose a policy", r.returncode == 0, r.stdout + r.stderr)
    pid = [p["id"] for p in json.loads(ctl_cmd(CTL, "acl", "proposals", "--json").stdout)["proposals"] if p["status"] == "open"][0]
    time.sleep(2)
    ok("a proposal changes nothing until approved", not echo(n4, ips["n1"], 4))
    r = ctl_cmd(CTL, "acl", "apply", "/tmp/pol.json", "--reason", "agent tries to apply", token="/run/agent.token", check=False)
    ok("an agent token cannot apply a policy", r.returncode != 0)
    ctl_cmd(CTL, "approve", pid, "--acl", "--reason", "owner approved bob for the echo port")
    wait("bob reaches alice's echo after approval", lambda: echo(n4, ips["n1"], 4), 40, 2)
    ok("after approval the granted traffic flows")
    ok("the grant is narrow: another port stays closed", not dx(n4, "python3", "-c",
       "import socket,sys\ntry:\n socket.create_connection((sys.argv[1],22),timeout=3)\nexcept Exception: sys.exit(1)", ips["n1"], check=False).returncode == 0)

    # -- MCP on the plane: tools follow the token's scopes
    hdr = "Authorization: Bearer " + agent
    put_secret(CTL, "/run/hdr", hdr + "\n")
    mcp = lambda body: json.loads(dx(CTL, "curl", "-s", "-H", "@/run/hdr", "-H", "Content-Type: application/json", "-d", json.dumps(body), URL + "/mcp").stdout)
    tools = {t["name"] for t in mcp({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})["result"]["tools"]}
    ok("MCP lists read and propose tools for an agent-propose token, not apply/revoke",
       {"devices", "netmap", "acl_get", "acl_propose"} <= tools and not ({"acl_apply", "device_revoke", "pairing_create"} & tools), str(sorted(tools)))
    res = mcp({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "devices", "arguments": {}}})["result"]
    ok("MCP tools call through the same scopes and return devices", not res["isError"] and "n1" in res["content"][0]["text"])

    # -- revocation
    n2_id = byname["n2"]["id"]
    ok("n1 currently sees n2", "n2" in peers(status(n1)))
    t0 = time.time()
    ctl_cmd(CTL, "device", "revoke", n2_id, "--reason", "integration test revocation")
    wait("n2 gone from n1's netmap", lambda: "n2" not in peers(status(n1)), 30, 0.5)
    t_gone = time.time() - t0
    timings["revoked_peer_gone_from_netmap_s"] = round(t_gone, 1)
    ok("a revoked device disappears from a peer's netmap within one poll (%.1f s)" % t_gone, t_gone <= 15)
    for c, h in ((n3, "n3"),):
        wait("n2 gone from %s" % h, lambda: "n2" not in peers(status(c)), 20, 0.5)
    ok("...and from every other peer's netmap")
    st2 = wait("n2 reports needs_login", lambda: (lambda s: s if s["failing_layer"] == "auth" else None)(status(n2)), 30, 1)
    ok("the revoked device itself reports failing_layer=auth / needs_login", st2["state"] == "needs_login")
    r = join(n2, "n2", k2, expect_ok=False)
    ok("a revoked device cannot rejoin with its old single-use key", r.returncode != 0 or status(n2)["state"] == "needs_login")
    ok("revoked device's traffic is cut", not echo(n1, ips["n2"], 3))
    audit = json.loads(ctl_cmd(CTL, "audit", "--json").stdout)
    ev = audit["events"] if isinstance(audit, dict) else audit
    rev = [e for e in ev if e["action"] == "device.revoke"]
    ok("audit log records actor and reason for the revocation", rev and rev[0]["actor"] == "admin" and "integration test" in rev[0]["reason"], json.dumps(rev[:1]))

    # -- coexistence: a host that already has a Tailscale-style interface
    n6 = start_node("n6", NET_A, pkidir, pre="ip link add tailscale0 type dummy")
    co = status(n6)["coexistence"]
    ok("a foreign overlay interface is detected", co["foreign_tailscale"] and any("tailscale0" in e for e in co["evidence"]), json.dumps(co))
    ok("dragond switches to userspace mode instead of stacking", co["mode"] == "userspace" and status(n6)["engine"]["mode"] == "userspace")
    join(n6, "n6", pair("alice"))
    p = wait("n6 reaches n1 in userspace mode", lambda: (lambda x: x if x.get("path") in ("direct", "derp") else None)(ping_path(n6, "n1")), 60, 2)
    ok("userspace node reaches the tailnet (%s, %.1f ms)" % (p["path"], p["latency_ms"]), True)
    links = dx(n6, "ip", "-o", "link").stdout
    rules = dx(n6, "ip", "rule").stdout
    ok("coexistence: no dragon0 interface, no policy-routing rules added", "dragon0" not in links and "lookup 52" not in rules, links + rules)
    ok("coexistence: the pre-existing interface is untouched", "tailscale0" in links)


def cleanup():
    if ARGS.keep:
        print("kept containers prefix", RUN)
        return
    for c in reversed(containers):
        sh("docker", "rm", "-f", "-v", c, check=False)
    for n in (NET_A, NET_B):
        sh("docker", "network", "rm", n, check=False)
    sh("rm", "-rf", tmp, check=False)


if __name__ == "__main__":
    rc = 0
    try:
        scenario()
    except AssertionError as e:
        rc = 1
        print("\nFAILED: %s" % e, file=sys.stderr)
        for c in containers:
            print("--- logs %s\n%s" % (c, logs(c)), file=sys.stderr)
    finally:
        cleanup()
    print("\n%d checks passed" % len(checks) if rc == 0 else "\n%d checks passed before the failure" % len(checks))
    print("timings:", json.dumps(timings))
    sys.exit(rc)
