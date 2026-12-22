"""Tests for deploy/ddns/dragonleap-ddns. Run: python3 tests/test_ddns.py"""

import importlib.machinery
import importlib.util
import os
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_loader = importlib.machinery.SourceFileLoader("dragonleap_ddns", str(ROOT / "deploy" / "ddns" / "dragonleap-ddns"))
_spec = importlib.util.spec_from_loader("dragonleap_ddns", _loader)
ddns = importlib.util.module_from_spec(_spec)
sys.modules["dragonleap_ddns"] = ddns
_loader.exec_module(ddns)


def make_cfg(**kw):
    base = dict(zone="example.com", name="home", token_file="/nonexistent", ip6="off")
    base.update(kw)
    return ddns.Config(**base)


def test_parse_env_comments_quotes_export():
    env = ddns.parse_env(
        '# comment\n\nA=1\nexport B="two words"\nC=\'single\'\nD=  spaced  \nE=a=b\n'
    )
    assert env == {"A": "1", "B": "two words", "C": "single", "D": "spaced", "E": "a=b"}


def test_parse_env_rejects_bad_lines():
    for bad in ("no equals here", "1BAD=x", "BAD-KEY=x"):
        try:
            ddns.parse_env(bad)
            raise AssertionError(f"accepted {bad!r}")
        except ddns.ConfigError:
            pass


def test_fqdn():
    assert make_cfg(name="@").fqdn == "example.com"
    assert make_cfg(name="home").fqdn == "home.example.com"
    assert make_cfg(name="home.", zone="example.com.").fqdn == "home.example.com"


def test_from_env_required_and_ranges():
    minimal = {"DRAGONLEAP_DDNS_ZONE": "example.com", "DRAGONLEAP_DDNS_TOKEN_FILE": "/t"}
    cfg = ddns.Config.from_env(minimal)
    assert cfg.ttl == 60 and cfg.interval == 90 and cfg.proxied is False
    for key, value in (
        ("DRAGONLEAP_DDNS_TTL", "59"),
        ("DRAGONLEAP_DDNS_TTL", "121"),
        ("DRAGONLEAP_DDNS_TTL", "abc"),
        ("DRAGONLEAP_DDNS_INTERVAL", "29"),
        ("DRAGONLEAP_DDNS_INTERVAL", "3601"),
        ("DRAGONLEAP_DDNS_IP4", "sometimes"),
        ("DRAGONLEAP_DDNS_IP6", "maybe"),
    ):
        try:
            ddns.Config.from_env(dict(minimal, **{key: value}))
            raise AssertionError(f"accepted {key}={value}")
        except ddns.ConfigError:
            pass
    try:
        ddns.Config.from_env(dict(minimal, DRAGONLEAP_DDNS_IP4="off", DRAGONLEAP_DDNS_IP6="off"))
        raise AssertionError("accepted both families off")
    except ddns.ConfigError:
        pass
    try:
        ddns.Config.from_env({})
        raise AssertionError("accepted empty env")
    except ddns.ConfigError:
        pass


def test_read_secret_modes_and_prefix():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "token")
        with open(path, "w") as f:
            f.write("tok123\n")
        os.chmod(path, 0o644)
        try:
            ddns.read_secret(path)
            raise AssertionError("accepted world-readable token")
        except ddns.ConfigError:
            pass
        os.chmod(path, 0o600)
        assert ddns.read_secret(path) == "tok123"
        with open(path, "w") as f:
            f.write("CLOUDFLARE_API_TOKEN=tok456\n")
        assert ddns.read_secret(path) == "tok456"
        with open(path, "w") as f:
            f.write("  \n")
        try:
            ddns.read_secret(path)
            raise AssertionError("accepted empty token")
        except ddns.ConfigError:
            pass


def test_plan():
    rec = ddns.Record("id1", "192.0.2.1", 60, False)
    assert ddns.plan(None, "192.0.2.1", 60, False) == "create"
    assert ddns.plan(rec, "192.0.2.1", 60, False) == "none"
    assert ddns.plan(rec, "192.0.2.2", 60, False) == "update"
    assert ddns.plan(rec, "192.0.2.1", 120, False) == "update"
    assert ddns.plan(rec, "192.0.2.1", 60, True) == "update"


def test_extract_ip():
    trace = "fl=1\nh=www.cloudflare.com\nip=192.0.2.7\nts=123\nvisit_scheme=https\n"
    assert ddns.extract_ip(trace, 4) == "192.0.2.7"
    assert ddns.extract_ip("192.0.2.7\n", 4) == "192.0.2.7"
    assert ddns.extract_ip("2001:db8::1\n", 6) == "2001:db8::1"
    assert ddns.extract_ip(trace, 6) is None
    assert ddns.extract_ip("999.1.1.1\n", 4) is None
    assert ddns.extract_ip("not an ip\n", 4) is None
    assert ddns.extract_ip("", 4) is None


class FakeCF:
    def __init__(self, store=None):
        self.store = dict(store or {})
        self.calls = []
        self.zone_lookups = 0

    def zone_id(self, zone):
        self.zone_lookups += 1
        return "looked-up-" + zone

    def records(self, zone_id, name, rtype):
        self.calls.append(("records", rtype))
        rec = self.store.get(rtype)
        return [rec] if rec else []

    def create(self, zone_id, name, rtype, ip, ttl, proxied):
        self.calls.append(("create", rtype, ip, ttl, proxied))
        self.store[rtype] = ddns.Record("new-" + rtype, ip, ttl, proxied)

    def update(self, zone_id, record_id, name, rtype, ip, ttl, proxied):
        self.calls.append(("update", rtype, ip, ttl, proxied))
        self.store[rtype] = ddns.Record(record_id, ip, ttl, proxied)


def with_ips(v4, v6):
    def deco(fn):
        def wrapped():
            real4, real6 = ddns.public_ip4, ddns.public_ip6
            ddns.public_ip4 = lambda: v4() if callable(v4) else v4
            ddns.public_ip6 = lambda: v6() if callable(v6) else v6
            try:
                fn()
            finally:
                ddns.public_ip4, ddns.public_ip6 = real4, real6
        wrapped.__name__ = fn.__name__
        return wrapped
    return deco


def boom():
    raise AssertionError("public_ip4 called with IP4=off")


@with_ips(boom, None)
def test_sync_ip4_off_never_detects_v4():
    cfg = make_cfg(ip4="off", ip6="auto")
    cf = FakeCF({"AAAA": ddns.Record("a1", "2001:db8::9", 60, False)})
    ddns.public_ip6 = lambda: "2001:db8::1"
    out = ddns.sync(cfg, cf)
    assert out == {"AAAA": "update 2001:db8::1"}
    assert ("update", "AAAA", "2001:db8::1", 60, False) in cf.calls


@with_ips("192.0.2.1", None)
def test_sync_no_v6_leaves_aaaa_alone():
    cfg = make_cfg(ip6="auto")
    cf = FakeCF({"AAAA": ddns.Record("a1", "2001:db8::9", 60, False)})
    out = ddns.sync(cfg, cf)
    assert out == {"A": "create 192.0.2.1"}
    assert not any(c[0] in ("create", "update") and c[1] == "AAAA" for c in cf.calls)
    assert cf.store["AAAA"].content == "2001:db8::9"


@with_ips("192.0.2.1", None)
def test_sync_create_update_none():
    cfg = make_cfg()
    cf = FakeCF()
    assert ddns.sync(cfg, cf) == {"A": "create 192.0.2.1"}
    assert ("create", "A", "192.0.2.1", 60, False) in cf.calls
    cf.calls.clear()
    assert ddns.sync(cfg, cf) == {"A": "none 192.0.2.1"}
    assert not any(c[0] in ("create", "update") for c in cf.calls)
    ddns.public_ip4 = lambda: "192.0.2.2"
    assert ddns.sync(cfg, cf) == {"A": "update 192.0.2.2"}
    assert ("update", "A", "192.0.2.2", 60, False) in cf.calls


@with_ips("192.0.2.1", None)
def test_sync_zone_id_config_skips_lookup():
    cf = FakeCF()
    ddns.sync(make_cfg(zone_id="fixed-zone"), cf)
    assert cf.zone_lookups == 0
    ddns.sync(make_cfg(), cf)
    assert cf.zone_lookups == 1


@with_ips("192.0.2.1", None)
def test_sync_corrects_proxied_record_to_dns_only():
    cfg = make_cfg()
    cf = FakeCF({"A": ddns.Record("a1", "192.0.2.1", 1, True)})
    assert ddns.sync(cfg, cf) == {"A": "update 192.0.2.1"}
    assert ("update", "A", "192.0.2.1", 60, False) in cf.calls


def test_save_state_atomic_and_modes():
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "sub", "state.json")
        ddns.save_state(path, {"epoch": 1, "records": {"A": "none 192.0.2.1"}})
        assert os.path.isfile(path) and not os.path.exists(path + ".tmp")
        assert os.stat(path).st_mode & 0o777 == 0o640
        ddns.save_state(path, {"epoch": 2})
        assert '"epoch": 2' in Path(path).read_text()


if __name__ == "__main__":
    failed = 0
    for name, fn in list(globals().items()):
        if name.startswith("test_"):
            try:
                fn(); print("ok  ", name)
            except Exception as e:
                failed += 1; print("FAIL", name, repr(e))
    sys.exit(1 if failed else 0)
