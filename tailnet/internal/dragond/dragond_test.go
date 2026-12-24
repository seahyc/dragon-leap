package dragond

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

var now = time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)

func peer(name, key string, online bool, cur, relay string) *LPeer {
	return &LPeer{ID: name, PublicKey: key, HostName: name, DNSName: name + ".t.example.com.", TailscaleIPs: []string{"100.64.0.9"}, Online: online, CurAddr: cur, Relay: relay}
}

func base() Inputs {
	ok := ProbeResult{OK: true, MS: 12, Detail: "fine"}
	return Inputs{
		Version: "0.1.0", Mode: "tun", EngineUp: true, ControlURL: "https://plane.example.com", Now: now, Probed: true,
		LS: &LStatus{Version: "1.106.6-tabc", BackendState: "Running",
			Self: &LPeer{HostName: "me", DNSName: "me.t.example.com.", TailscaleIPs: []string{"100.64.0.1"}, Relay: "dl"},
			CurrentTailnet: &struct {
				Name            string
				MagicDNSSuffix  string
				MagicDNSEnabled bool
			}{MagicDNSEnabled: true},
			Peer: map[string]*LPeer{"k1": peer("other", "k1", true, "192.0.2.5:41641", "dl")}},
		Control: &ok, DNS: &ok,
		DERP: []RegionProbe{{ID: 900, Code: "dl", ProbeResult: ok}},
	}
}

func failing(st Status) string {
	if st.FailingLayer == nil {
		return ""
	}
	return *st.FailingLayer
}

func TestAssembleHealthy(t *testing.T) {
	st := Assemble(base())
	if st.Health != "working" || st.State != "connected" || failing(st) != "" || st.Path.Summary != "direct" {
		t.Fatalf("%+v", st)
	}
	if len(st.Layers) != 6 || st.Layers[0].Name != "engine" || st.Layers[5].Name != "path" {
		t.Errorf("layers: %+v", st.Layers)
	}
	if st.Engine.Version != "1.106.6" || st.Self.DNSName != "me.t.example.com" {
		t.Errorf("self/engine: %+v %+v", st.Self, st.Engine)
	}
}

func TestAssembleFailingLayers(t *testing.T) {
	cases := map[string]struct {
		mutate func(*Inputs)
		layer  string
		state  string
	}{
		"engine down":  {func(i *Inputs) { i.EngineUp, i.LS = false, nil }, "engine", "error"},
		"needs login":  {func(i *Inputs) { i.LS.BackendState = "NeedsLogin" }, "auth", "needs_login"},
		"control down": {func(i *Inputs) { i.Control = &ProbeResult{Detail: "cannot reach"} }, "control", "degraded"},
		"derp all down": {func(i *Inputs) {
			i.DERP = []RegionProbe{{ID: 900, Code: "dl", ProbeResult: ProbeResult{Detail: "refused"}}}
		}, "derp", "degraded"},
		"home derp down": {func(i *Inputs) {
			i.DERP = append(i.DERP, RegionProbe{ID: 901, Code: "x", ProbeResult: ProbeResult{OK: true}})
			i.DERP[0].OK = false
		}, "derp", "degraded"},
		"dns broken":       {func(i *Inputs) { i.DNS = &ProbeResult{Detail: "no answer"} }, "dns", "degraded"},
		"peer unreachable": {func(i *Inputs) { i.LS.Peer["k1"] = peer("other", "k1", true, "", "") }, "path", "degraded"},
		"ping failed": {func(i *Inputs) {
			i.Pings = map[string]PeerPing{"k1": {OK: false, At: now}}
		}, "path", "degraded"},
	}
	for name, c := range cases {
		in := base()
		c.mutate(&in)
		st := Assemble(in)
		if failing(st) != c.layer || st.State != c.state || st.Health == "working" {
			t.Errorf("%s: failing=%q state=%q health=%q detail=%q", name, failing(st), st.State, st.Health, st.Detail)
		}
		if st.SuggestedFix == nil || *st.SuggestedFix == "" {
			t.Errorf("%s: no suggested fix", name)
		}
	}
}

func TestAssembleFirstFailureWinsAndLaterLayersSkip(t *testing.T) {
	in := base()
	in.LS.BackendState = "NeedsLogin"
	in.Control = &ProbeResult{Detail: "down"}
	st := Assemble(in)
	if failing(st) != "auth" {
		t.Fatalf("auth must outrank control: %q", failing(st))
	}
	for _, l := range st.Layers[2:] {
		if !l.Skipped {
			t.Errorf("layer %s should be skipped once auth fails", l.Name)
		}
	}
}

func TestAssembleStoppedAndStarting(t *testing.T) {
	in := base()
	in.LS.BackendState = "Stopped"
	if st := Assemble(in); st.State != "stopped" || st.Health != "off" || failing(st) != "" {
		t.Errorf("stopped: %+v", st)
	}
	in.LS.BackendState = "Starting"
	if st := Assemble(in); st.State != "starting" {
		t.Errorf("starting: %+v", st)
	}
}

func TestAssemblePathClassification(t *testing.T) {
	in := base()
	in.LS.Peer["k2"] = peer("viarelay", "k2", true, "", "dl")
	in.LS.Peer["k3"] = peer("gone", "k3", false, "", "")
	st := Assemble(in)
	if st.Path.Direct != 1 || st.Path.DERP != 1 || st.Path.None != 0 || st.Path.Summary != "mixed" {
		t.Errorf("path: %+v", st.Path)
	}
	// A fresh disco ping overrides what the idle status shows.
	lat := 3.0
	in.Pings = map[string]PeerPing{"k2": {OK: true, Direct: true, Endpoint: "192.0.2.7:1", LatencyMS: lat, At: now}}
	st = Assemble(in)
	if st.Path.Direct != 2 || st.Path.Summary != "direct" {
		t.Errorf("ping override: %+v", st.Path)
	}
	in.Pings["k2"] = PeerPing{OK: true, Direct: true, At: now.Add(-time.Hour)}
	if st = Assemble(in); st.Path.Direct != 1 {
		t.Errorf("stale ping used: %+v", st.Path)
	}
	// With no peers the path layer is skipped, not failed.
	in = base()
	in.LS.Peer = nil
	if st = Assemble(in); st.Path.Summary != "no_peers" || failing(st) != "" || !st.Layers[5].Skipped {
		t.Errorf("no peers: %+v", st)
	}
}

func TestAssembleDNSSkippedWhenMagicDNSOff(t *testing.T) {
	in := base()
	in.LS.CurrentTailnet.MagicDNSEnabled = false
	in.DNS = nil
	st := Assemble(in)
	if !st.Layers[4].Skipped || failing(st) != "" {
		t.Errorf("%+v", st.Layers[4])
	}
}

func TestKeyExpiryWarning(t *testing.T) {
	in := base()
	exp := now.Add(48 * time.Hour)
	in.LS.Self.KeyExpiry = &exp
	if st := Assemble(in); !strings.Contains(st.Layers[1].Detail, "expires 2026-12-20") {
		t.Errorf("%s", st.Layers[1].Detail)
	}
}

func fakeRoot(t *testing.T, ifaces []string, procs map[string]string) string {
	root := t.TempDir()
	os.MkdirAll(filepath.Join(root, "sys/class/net"), 0o755)
	for _, i := range ifaces {
		os.MkdirAll(filepath.Join(root, "sys/class/net", i), 0o755)
	}
	for pid, cmd := range procs {
		d := filepath.Join(root, "proc", pid)
		os.MkdirAll(d, 0o755)
		os.WriteFile(filepath.Join(d, "comm"), []byte("tailscaled\n"), 0o644)
		os.WriteFile(filepath.Join(d, "cmdline"), []byte(cmd), 0o644)
	}
	return root
}

func TestDetectForeignTailscale(t *testing.T) {
	if ev := DetectForeign(fakeRoot(t, []string{"lo", "eth0"}, nil), "/x/ts.sock"); len(ev) != 0 {
		t.Errorf("clean host: %v", ev)
	}
	ev := DetectForeign(fakeRoot(t, []string{"lo", "tailscale0"}, map[string]string{"123": "/usr/sbin/tailscaled\x00--state=/var/lib/tailscale/tailscaled.state"}), "/x/ts.sock")
	if len(ev) != 2 {
		t.Errorf("foreign host: %v", ev)
	}
	// Our own engine child is not foreign.
	ev = DetectForeign(fakeRoot(t, nil, map[string]string{"9": "dragond-engine\x00--socket=/x/ts.sock"}), "/x/ts.sock")
	if len(ev) != 0 {
		t.Errorf("own engine flagged: %v", ev)
	}
	// A Tailscale in userspace mode has no interface or routes to collide with; anything else counts.
	for cmd, want := range map[string]int{
		"/usr/sbin/tailscaled\x00--port=41641\x00--tun=userspace-networking\x00": 0,
		"/usr/sbin/tailscaled\x00--tun\x00userspace-networking":                  0,
		"/usr/sbin/tailscaled\x00--tun=tailscale0,userspace-networking":          1,
		"/usr/sbin/tailscaled\x00--tun=userspace-networking\x00--tun=tailscale0": 1,
		"/usr/sbin/tailscaled\x00--state=/x/userspace-networking":                1,
		"/usr/sbin/tailscaled\x00--tun":                                          1,
	} {
		if ev := DetectForeign(fakeRoot(t, []string{"lo"}, map[string]string{"5": cmd}), "/x/ts.sock"); len(ev) != want {
			t.Errorf("%q: %v, want %d", cmd, ev, want)
		}
	}
	// Its leftover interface still counts.
	if ev := DetectForeign(fakeRoot(t, []string{"tailscale0"}, map[string]string{"5": "tailscaled\x00--tun=userspace-networking"}), "/x/ts.sock"); len(ev) != 1 {
		t.Errorf("leftover interface: %v", ev)
	}
}

func TestResolveMode(t *testing.T) {
	foreign := []string{"network interface tailscale0"}
	if m, _, err := ResolveMode("auto", foreign, true, true); m != "userspace" || err != nil {
		t.Errorf("auto+foreign: %s %v", m, err)
	}
	if m, _, err := ResolveMode("auto", nil, true, true); m != "tun" || err != nil {
		t.Errorf("auto clean: %s %v", m, err)
	}
	if m, _, _ := ResolveMode("auto", nil, false, true); m != "userspace" {
		t.Errorf("auto non-root: %s", m)
	}
	if _, _, err := ResolveMode("tun", foreign, true, true); err == nil {
		t.Error("explicit tun with a foreign Tailscale must be refused, not stacked")
	}
	if _, _, err := ResolveMode("tun", nil, false, true); err == nil {
		t.Error("tun without root accepted")
	}
}

func TestResolvePeer(t *testing.T) {
	ls := &LStatus{Peer: map[string]*LPeer{"k": peer("Other", "k", true, "", "dl")}}
	for _, n := range []string{"other", "Other", "other.t.example.com", "other.t.example.com.", "100.64.0.9"} {
		if _, err := ResolvePeer(ls, n); err != nil {
			t.Errorf("%q: %v", n, err)
		}
	}
	if _, err := ResolvePeer(ls, "nobody"); err == nil {
		t.Error("unknown peer resolved")
	}
}

func TestProposals(t *testing.T) {
	s := NewProposalStore(t.TempDir())
	if _, err := s.Add(Proposal{Kind: "routes", Value: "not-a-cidr", Why: "because"}); err == nil {
		t.Error("bad cidr accepted")
	}
	if _, err := s.Add(Proposal{Kind: "exit", Value: "peer", Why: ""}); err == nil {
		t.Error("proposal without evidence accepted")
	}
	p, err := s.Add(Proposal{Kind: "routes", Value: "192.168.1.0/24", Why: "reach the printer", By: "agent"})
	if err != nil || p.Status != "open" {
		t.Fatal(err, p)
	}
	applied := 0
	got, err := s.Answer(nil, p.ID, "no", func(Proposal) error { applied++; return nil })
	if err != nil || got.Status != "declined" || applied != 0 {
		t.Errorf("decline applied something: %+v %d", got, applied)
	}
	if _, err := s.Answer(nil, p.ID, "yes", func(Proposal) error { applied++; return nil }); err == nil || applied != 0 {
		t.Error("a decided proposal was applied")
	}
	p2, _ := s.Add(Proposal{Kind: "exit", Value: "gw", Why: "faster"})
	if got, _ = s.Answer(nil, p2.ID, "yes", func(Proposal) error { applied++; return nil }); got.Status != "applied" || applied != 1 {
		t.Errorf("yes: %+v", got)
	}
	p3, _ := s.Add(Proposal{Kind: "exit", Value: "gw", Why: "faster"})
	if got, _ = s.Answer(nil, p3.ID, "yes", func(Proposal) error { return os.ErrPermission }); got.Status != "failed" {
		t.Errorf("failed apply: %+v", got)
	}
}

func TestConfig(t *testing.T) {
	if _, err := LoadConfig("../../../deploy/dragond/dragond.toml.example"); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(t.TempDir(), "d.toml")
	os.WriteFile(p, []byte("bogus=1\n"), 0o600)
	if _, err := LoadConfig(p); err == nil {
		t.Error("unknown key accepted")
	}
	os.WriteFile(p, []byte("[engine]\nmode=\"sideways\"\n"), 0o600)
	if _, err := LoadConfig(p); err == nil {
		t.Error("bad mode accepted")
	}
}

func TestControlURLChecks(t *testing.T) {
	for _, ok := range []string{"https://plane.example.com", "http://127.0.0.1:8080", "http://localhost"} {
		if err := checkControlURL(ok); err != nil {
			t.Errorf("%s: %v", ok, err)
		}
	}
	for _, bad := range []string{"", "plane.example.com", "http://plane.example.com", "https://controlplane.tailscale.com", "http://192.0.2.1", "https://"} {
		if err := checkControlURL(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
}

func TestAgentSocketCannotChangeOrDecide(t *testing.T) {
	cfg := DefaultConfig()
	cfg.StateDir = t.TempDir()
	a := NewAPI(NewDaemon(&cfg, "userspace", Coexistence{}))
	agent, full := a.Handler(true), a.Handler(false)
	// routed reports whether the mux has a handler for the request (a handler may still answer 404).
	routed := func(h http.Handler, method, path string) bool {
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(method, path, strings.NewReader("{}")))
		return rec.Code != 405 && !strings.Contains(rec.Body.String(), "page not found")
	}
	for _, c := range [][2]string{{"POST", "/v1/up"}, {"POST", "/v1/down"}, {"POST", "/v1/logout"}, {"POST", "/v1/exit"}, {"POST", "/v1/proposals/p1/answer"}} {
		if routed(agent, c[0], c[1]) {
			t.Errorf("agent socket serves %s %s", c[0], c[1])
		}
		if !routed(full, c[0], c[1]) {
			t.Errorf("full socket lacks %s %s", c[0], c[1])
		}
	}
	for _, c := range [][2]string{{"GET", "/v1/status"}, {"GET", "/v1/proposals"}, {"POST", "/v1/proposals"}, {"POST", "/v1/ping"}} {
		if !routed(agent, c[0], c[1]) {
			t.Errorf("agent socket lacks %s %s", c[0], c[1])
		}
	}
}

func TestForeignFromPSOnMac(t *testing.T) {
	ps := `    1 /sbin/launchd
88234 /Library/SystemExtensions/F47F5832/io.tailscale.ipn.macsys.network-extension.systemextension/Contents/MacOS/io.tailscale.ipn.macsys.network-extension
  501 /Applications/Tailscale.app/Contents/MacOS/Tailscale
  900 /usr/local/bin/tailscaled --state=/var/lib/tailscale/tailscaled.state
  901 /Users/me/Library/Application Support/DragonLeap/tailnet/lib/dragond-engine --socket=/Users/me/Library/Application Support/DragonLeap/tailnet/state/engine/ts.sock --tun=userspace-networking
  902 /bin/zsh -c echo tailscaled is mentioned here`
	ev := ForeignFromPS(ps, "/Users/me/Library/Application Support/DragonLeap/tailnet/state/engine/ts.sock")
	if len(ev) != 1 || ev[0] != "tailscaled process 900" { // the idle network extension (88234) is not evidence
		t.Fatalf("evidence = %q", ev)
	}
	if ev := ForeignFromPS("    1 /sbin/launchd\n 7 /Applications/Safari.app/Contents/MacOS/Safari\n", ""); len(ev) != 0 {
		t.Fatalf("false positive: %q", ev)
	}
}

func TestForeignFromAddrs(t *testing.T) {
	ev := ForeignFromAddrs(map[string][]string{
		"en0":   {"192.168.1.5/24", "fe80::1/64"},
		"utun4": {"100.99.1.2/32", "fd7a:115c:a1e0::1/128"},
		"lo0":   {"127.0.0.1/8"},
	})
	if len(ev) != 1 || ev[0] != "network interface utun4 holds a Tailscale address" {
		t.Fatalf("evidence = %q", ev)
	}
	if len(ForeignFromAddrs(map[string][]string{"en0": {"100.63.255.255/32", "100.128.0.1/32"}})) != 0 {
		t.Fatal("addresses just outside 100.64.0.0/10 must not match")
	}
}

func TestTunNameDefaultsAndValidation(t *testing.T) {
	if DefaultTunName("darwin") != "utun" || DefaultTunName("linux") != "dragon0" {
		t.Fatal("default tunnel device names")
	}
	c := DefaultConfig()
	if err := c.Validate(); err != nil {
		t.Fatalf("defaults must validate: %v", err)
	}
	c.Engine.TunName = "bad name with spaces/and-a-slash-that-is-far-too-long"
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "tun_name") {
		t.Fatalf("a bad device name must be refused, got %v", err)
	}
}

func TestMacRootCanUseTunUnlessAnotherOverlayRuns(t *testing.T) {
	// macOS reports a tunnel device to root, so auto picks tun when nothing else owns the routes.
	if m, _, err := ResolveMode("auto", nil, true, true); m != "tun" || err != nil {
		t.Fatalf("root with a tunnel device and no foreign overlay: %q %v", m, err)
	}
	if m, _, err := ResolveMode("auto", nil, false, true); m != "userspace" || err != nil {
		t.Fatalf("a per-user agent (not root) stays userspace: %q %v", m, err)
	}
	idle := ForeignFromPS("  412 /Library/SystemExtensions/X/io.tailscale.ipn.macsys.network-extension.systemextension/Contents/MacOS/io.tailscale.ipn.macsys.network-extension\n", "")
	if len(idle) != 0 {
		t.Fatalf("a loaded but disconnected Tailscale extension owns nothing and must not block tun: %q", idle)
	}
	// A connected one holds a Tailscale address on its utun, which is what blocks us.
	foreign := ForeignFromAddrs(map[string][]string{"utun4": {"100.99.1.2/32"}, "en0": {"192.168.1.5/24"}})
	if len(foreign) == 0 {
		t.Fatal("a connected Tailscale must count as foreign")
	}
	if m, _, _ := ResolveMode("auto", foreign, true, true); m != "userspace" {
		t.Fatalf("a running Tailscale app keeps us in userspace: %q", m)
	}
	if _, _, err := ResolveMode("tun", foreign, true, true); err == nil {
		t.Fatal("an explicit tun beside Tailscale is refused")
	}
}

func TestOwnEngineIsRecognisedSoItsTunnelIsNotForeign(t *testing.T) {
	sock := "/var/lib/dragonleap/dragond/engine/ts.sock"
	ours := "  900 /usr/local/lib/dragonleap/dragond-engine --state=/x --socket=" + sock + " --port=41642 --tun=utun\n"
	if !OwnEngineRunning(ours, sock) {
		t.Fatal("our engine must be recognised")
	}
	if OwnEngineRunning("  412 /usr/local/bin/tailscaled --socket=/var/run/tailscaled.socket\n", sock) {
		t.Fatal("another tailscaled is not ours")
	}
	if OwnEngineRunning(ours, "") {
		t.Fatal("no socket, no match")
	}
	if len(ForeignFromPS(ours, sock)) != 0 {
		t.Fatal("our engine is not foreign")
	}
}
