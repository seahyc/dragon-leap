package plane

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeCfg(t *testing.T, body string) string {
	p := filepath.Join(t.TempDir(), "plane.toml")
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestExampleConfigLoads(t *testing.T) {
	if _, err := LoadConfig("../../../deploy/plane/plane.toml.example"); err != nil {
		t.Fatal(err)
	}
}

func TestConfigRefusesUnknownKeysAndInsecureDefaults(t *testing.T) {
	base := "[server]\npublic_url=\"https://plane.example.com\"\nlisten=\"127.0.0.1:8443\"\n[network]\nbase_domain=\"t.example.com\"\n"
	if _, err := LoadConfig(writeCfg(t, base)); err != nil {
		t.Fatalf("valid config rejected: %v", err)
	}
	cases := map[string]string{
		"unknown key":         base + "bogus = 1\n",
		"plain http public":   strings.Replace(base, "https://", "http://", 1),
		"public no tls":       strings.Replace(base, "127.0.0.1:8443", "0.0.0.0:8443", 1),
		"headscale non-local": base + "[headscale]\nlisten=\"0.0.0.0:8080\"\n",
		"ttl order":           base + "[pairing]\ndefault_ttl=\"2h\"\nmax_ttl=\"1h\"\n",
		"no base domain":      strings.Replace(base, "t.example.com", "", 1),
		"host inside base":    strings.Replace(base, "t.example.com", "example.com", 1),
	}
	for name, body := range cases {
		if _, err := LoadConfig(writeCfg(t, body)); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func testCfg() *Config {
	c := DefaultConfig()
	c.StateDir = "/var/lib/x"
	c.Server.PublicURL = "https://plane.example.com"
	c.Network.BaseDomain = "t.example.com"
	c.DERP.ExtraRegion = []ExtraRegion{{ID: 901, Code: "cloud", Name: "Cloud", Hostname: "derp.example.com"}}
	return &c
}

func TestHeadscaleConfigIsOwnDERPOnlyAndLoopback(t *testing.T) {
	y := RenderHeadscaleConfig(testCfg())
	for _, want := range []string{
		`server_url: "https://plane.example.com"`, `listen_addr: "127.0.0.1:8080"`, "urls: []",
		"enabled: true", "region_id: 900", "mode: database", "logtail:\n  enabled: false",
		"taildrop:\n  enabled: false", `metrics_listen_addr: ""`, "derp-extra.yaml",
	} {
		if !strings.Contains(y, want) {
			t.Errorf("config lacks %q:\n%s", want, y)
		}
	}
	if strings.Contains(y, "tailscale.com") {
		t.Error("config must not reference Tailscale's public DERP map")
	}
	d := RenderExtraDERP(testCfg())
	if !strings.Contains(d, "regionid: 901") || !strings.Contains(d, "derpport: 443") || !strings.Contains(d, "stunport: 3478") {
		t.Errorf("extra DERP: %s", d)
	}
	m := EffectiveDERPMap(testCfg())
	if len(m) != 2 || m[0].Nodes[0].DERPPort != 443 || !m[0].Embedded {
		t.Errorf("derp map: %+v", m)
	}
}

func TestEdgeProxiesOnlyControlPaths(t *testing.T) {
	for p, want := range map[string]bool{
		"/key": true, "/ts2021": true, "/derp": true, "/derp/probe": true, "/bootstrap-dns": true,
		"/api/v1/node": false, "/metrics": false, "/swagger/v1/openapiv2.json": false, "/debug/pprof": false,
		"/register/abc": false, "/keyfoo": false, "/health": false,
	} {
		if isControlPath(p) != want {
			t.Errorf("isControlPath(%q) = %v", p, !want)
		}
	}
}

var accts = map[string]bool{"alice": true, "bob": true}

func policy(t *testing.T, s string) *Policy {
	p, err := DecodePolicy(json.RawMessage(s))
	if err != nil {
		t.Fatal(err)
	}
	return p
}

func TestPolicyRenderBaselineIsPerAccountOnly(t *testing.T) {
	doc, errs := policy(t, `{"rules":[]}`).Render(accts, true)
	if len(errs) != 0 {
		t.Fatal(errs)
	}
	b, _ := json.Marshal(doc)
	if string(b) != `{"acls":[{"action":"accept","dst":["alice@:*"],"src":["alice@"]},{"action":"accept","dst":["bob@:*"],"src":["bob@"]}]}` {
		t.Errorf("baseline: %s", b)
	}
	doc, _ = policy(t, `{"rules":[]}`).Render(accts, false)
	if n := len(doc["acls"].([]map[string]any)); n != 0 {
		t.Errorf("same_account_allow=false must render no rules, got %d", n)
	}
}

func TestPolicyRenderRulesGroupsTags(t *testing.T) {
	p := policy(t, `{"groups":{"group:ops":["alice"]},"tag_owners":{"tag:server":["group:ops"]},
	 "rules":[{"action":"accept","src":["group:ops","bob"],"dst":[{"to":"tag:server","ports":"22,443"}],"proto":"tcp"}]}`)
	_, errs := p.Render(accts, true)
	if len(errs) != 1 || !strings.Contains(errs[0], `"bob"`) {
		t.Fatalf("a bare account name must be refused (use account:bob): %v", errs)
	}
	p = policy(t, `{"groups":{"group:ops":["alice"]},"tag_owners":{"tag:server":["group:ops"]},
	 "rules":[{"action":"accept","src":["group:ops","account:bob"],"dst":[{"to":"tag:server","ports":"22,443"},{"to":"10.0.0.0/8","ports":"80-90"}],"proto":"tcp"}]}`)
	doc, errs := p.Render(accts, false)
	if len(errs) != 0 {
		t.Fatal(errs)
	}
	b, _ := json.Marshal(doc)
	want := `{"acls":[{"action":"accept","dst":["tag:server:22,443","10.0.0.0/8:80-90"],"proto":"tcp","src":["group:ops","bob@"]}],"groups":{"group:ops":["alice@"]},"tagOwners":{"tag:server":["group:ops"]}}`
	if string(b) != want {
		t.Errorf("got  %s\nwant %s", b, want)
	}
}

func TestPolicyValidationErrors(t *testing.T) {
	bad := map[string]string{
		"unknown account":  `{"rules":[{"action":"accept","src":["account:nobody"],"dst":[{"to":"*","ports":"*"}]}]}`,
		"undefined group":  `{"rules":[{"action":"accept","src":["group:x"],"dst":[{"to":"*","ports":"*"}]}]}`,
		"tag no owner":     `{"rules":[{"action":"accept","src":["*"],"dst":[{"to":"tag:web","ports":"80"}]}]}`,
		"bad ports":        `{"rules":[{"action":"accept","src":["*"],"dst":[{"to":"*","ports":"0"}]}]}`,
		"reversed range":   `{"rules":[{"action":"accept","src":["*"],"dst":[{"to":"*","ports":"90-80"}]}]}`,
		"deny action":      `{"rules":[{"action":"deny","src":["*"],"dst":[{"to":"*","ports":"*"}]}]}`,
		"ipv6 selector":    `{"rules":[{"action":"accept","src":["fd00::1"],"dst":[{"to":"*","ports":"*"}]}]}`,
		"empty src":        `{"rules":[{"action":"accept","src":[],"dst":[{"to":"*","ports":"*"}]}]}`,
		"bad proto":        `{"rules":[{"action":"accept","src":["*"],"dst":[{"to":"*","ports":"*"}],"proto":"gre"}]}`,
		"tag owner nobody": `{"tag_owners":{"tag:a":["nobody"]},"rules":[]}`,
	}
	for name, body := range bad {
		if _, errs := policy(t, body).Render(accts, true); len(errs) == 0 {
			t.Errorf("%s: accepted", name)
		}
	}
	if _, err := DecodePolicy(json.RawMessage(`{"rules":[],"typo":1}`)); err == nil {
		t.Error("unknown policy field accepted")
	}
}

func TestStoreTokensAndAudit(t *testing.T) {
	st, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	tok, secret, err := st.CreateToken("agent", Presets["agent-read"], "")
	if err != nil {
		t.Fatal(err)
	}
	if got, ok := st.Authenticate(secret); !ok || got.ID != tok.ID {
		t.Fatal("secret does not authenticate")
	}
	if _, ok := st.Authenticate(secret + "x"); ok {
		t.Fatal("tampered secret authenticated")
	}
	if _, ok := st.Authenticate("dpl_t1_" + strings.Repeat("A", 43)); ok {
		t.Fatal("guess authenticated")
	}
	if tok.Has("devices:write") || !tok.Has("devices:read") {
		t.Error("scopes wrong")
	}
	raw, _ := os.ReadFile(filepath.Join(st.dir, "state.json"))
	if strings.Contains(string(raw), secret) {
		t.Fatal("secret stored in clear")
	}
	if _, _, err := st.CreateToken("agent", nil, ""); err == nil {
		t.Error("duplicate name accepted")
	}
	if _, _, err := st.CreateToken("x", []string{"nonsense"}, ""); err == nil {
		t.Error("unknown scope accepted")
	}
	st.Audit(AuditEvent{Actor: "a", Action: "x", OK: true})
	st.Audit(AuditEvent{Actor: "a", Action: "y", OK: true})
	ev, _ := st.AuditTail(1)
	if len(ev) != 1 || ev[0].Action != "y" {
		t.Errorf("tail: %+v", ev)
	}
	fi, _ := os.Stat(filepath.Join(st.dir, "audit.jsonl"))
	if fi.Mode().Perm() != 0o600 {
		t.Errorf("audit mode %v", fi.Mode().Perm())
	}
}

func TestVerifyBinaryRefusesWrongChecksum(t *testing.T) {
	p := filepath.Join(t.TempDir(), "hs")
	os.WriteFile(p, []byte("not headscale"), 0o700)
	if err := VerifyBinary(p, strings.Repeat("0", 64)); err == nil {
		t.Fatal("wrong checksum accepted")
	}
	if err := VerifyBinary(p, ""); err != nil {
		t.Fatal(err)
	}
}
