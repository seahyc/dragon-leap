package plane

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

// fakeHS is just enough of Headscale's REST API to exercise the product API's own logic.
type fakeHS struct {
	mu       sync.Mutex
	users    []HSUser
	nodes    []HSNode
	keys     []map[string]any
	policy   string
	lastTags []string
}

func (f *fakeHS) handler() http.Handler {
	m := http.NewServeMux()
	m.HandleFunc("GET /api/v1/user", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{"users": f.users})
	})
	m.HandleFunc("POST /api/v1/user", func(w http.ResponseWriter, r *http.Request) {
		var in struct{ Name string }
		json.NewDecoder(r.Body).Decode(&in)
		u := HSUser{ID: fmt.Sprint(len(f.users) + 1), Name: in.Name}
		f.users = append(f.users, u)
		json.NewEncoder(w).Encode(map[string]any{"user": u})
	})
	m.HandleFunc("GET /api/v1/node", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{"nodes": f.nodes})
	})
	m.HandleFunc("GET /api/v1/node/{id}", func(w http.ResponseWriter, r *http.Request) {
		for _, n := range f.nodes {
			if n.ID == r.PathValue("id") {
				json.NewEncoder(w).Encode(map[string]any{"node": n})
				return
			}
		}
		http.Error(w, `{"message":"not found"}`, 404)
	})
	m.HandleFunc("POST /api/v1/preauthkey", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			User    string
			ACLTags []string `json:"aclTags"`
		}
		json.NewDecoder(r.Body).Decode(&in)
		f.lastTags = in.ACLTags
		json.NewEncoder(w).Encode(map[string]any{"preAuthKey": map[string]any{"id": "1", "key": "hskey-auth-SECRETSECRET"}})
	})
	m.HandleFunc("GET /api/v1/policy", func(w http.ResponseWriter, r *http.Request) {
		if f.policy == "" {
			http.Error(w, `{"message":"acl policy not found"}`, 500)
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"policy": f.policy})
	})
	m.HandleFunc("POST /api/v1/policy/check", func(w http.ResponseWriter, r *http.Request) { w.Write([]byte("{}")) })
	m.HandleFunc("PUT /api/v1/policy", func(w http.ResponseWriter, r *http.Request) {
		var in struct{ Policy string }
		json.NewDecoder(r.Body).Decode(&in)
		f.policy = in.Policy
		w.Write([]byte("{}"))
	})
	return m
}

type rig struct {
	t      *testing.T
	api    *Server
	edge   http.Handler
	st     *Store
	admin  string
	alice  string // restricted to account alice, pairing + devices
	agent  string
	hs     *fakeHS
	proxed []string
}

func newRig(t *testing.T) *rig {
	f := &fakeHS{users: []HSUser{{ID: "1", Name: "alice"}, {ID: "2", Name: "bob"}},
		nodes: []HSNode{
			{ID: "10", Name: "a1", GivenName: "a1", User: HSUser{Name: "alice"}, IPAddresses: []string{"100.64.0.1"}},
			{ID: "20", Name: "b1", GivenName: "b1", User: HSUser{Name: "bob"}, IPAddresses: []string{"100.64.0.2"}},
		}}
	back := httptest.NewServer(f.handler())
	t.Cleanup(back.Close)
	cfg := testCfg()
	cfg.Headscale.Listen = strings.TrimPrefix(back.URL, "http://")
	cfg.DERP.ExtraRegion = nil
	st, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	srv := NewServer(cfg, st, NewHS(cfg.Headscale.Listen, func() string { return "k" }), NewSupervisor(cfg))
	mk := func(name string, scopes []string, acct string) string {
		_, sec, err := st.CreateToken(name, scopes, acct)
		if err != nil {
			t.Fatal(err)
		}
		return sec
	}
	r := &rig{t: t, api: srv, st: st, hs: f}
	r.admin = mk("admin", Presets["admin"], "")
	r.alice = mk("alice-bot", []string{"devices:read", "devices:write", "pairing:write", "netmap:read", "derp:read", "accounts:read", "acl:read", "audit:read"}, "alice")
	r.agent = mk("agent", Presets["agent-propose"], "")
	// An edge in front of a recording fake backend, to see what would be proxied.
	proxied := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, q *http.Request) {
		r.proxed = append(r.proxed, q.URL.RequestURI())
		w.Write([]byte("proxied"))
	}))
	t.Cleanup(proxied.Close)
	cfg2 := *cfg
	cfg2.Headscale.Listen = strings.TrimPrefix(proxied.URL, "http://")
	r.edge = Edge(&cfg2, srv.Routes())
	return r
}

func (r *rig) do(tok, method, path string, body any) (int, string) {
	var rd *bytes.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	} else {
		rd = bytes.NewReader(nil)
	}
	req := httptest.NewRequest(method, path, rd)
	if body != nil {
		req.ContentLength = int64(rd.Len())
	}
	if tok != "" {
		req.Header.Set("Authorization", "Bearer "+tok)
	}
	rec := httptest.NewRecorder()
	r.api.Routes().ServeHTTP(rec, req)
	return rec.Code, rec.Body.String()
}

func TestRestrictedTokenCannotMintTaggedPairings(t *testing.T) {
	r := newRig(t)
	code, body := r.do(r.alice, "POST", "/v1/pairings", map[string]any{"account": "alice", "tags": []string{"tag:prod-db"}})
	if code != 403 || r.hs.lastTags != nil {
		t.Fatalf("restricted token minted a tagged key: %d %s tags=%v", code, body, r.hs.lastTags)
	}
	// Even an unrestricted token needs the tag to exist in the policy.
	if code, _ := r.do(r.admin, "POST", "/v1/pairings", map[string]any{"account": "alice", "tags": []string{"tag:prod-db"}}); code != 400 {
		t.Fatalf("undefined tag accepted: %d", code)
	}
	pol := map[string]any{"policy": map[string]any{"tag_owners": map[string]any{"tag:prod-db": []string{"alice"}}, "rules": []any{}}, "reason": "define the tag"}
	if code, b := r.do(r.admin, "PUT", "/v1/acl", pol); code != 200 {
		t.Fatalf("apply: %d %s", code, b)
	}
	if code, b := r.do(r.admin, "POST", "/v1/pairings", map[string]any{"account": "alice", "tags": []string{"tag:prod-db"}}); code != 201 || len(r.hs.lastTags) != 1 {
		t.Fatalf("defined tag refused: %d %s", code, b)
	}
}

func TestRestrictedTokenSeesOnlyItsAccount(t *testing.T) {
	r := newRig(t)
	if code, body := r.do(r.alice, "GET", "/v1/devices", nil); code != 200 || strings.Contains(body, `"b1"`) || !strings.Contains(body, `"a1"`) {
		t.Errorf("list: %d %s", code, body)
	}
	if code, _ := r.do(r.alice, "GET", "/v1/devices?account=bob", nil); code != 403 {
		t.Errorf("cross-account list: %d", code)
	}
	if code, _ := r.do(r.alice, "GET", "/v1/devices/20", nil); code != 404 {
		t.Errorf("another account's device must look absent: %d", code)
	}
	if code, _ := r.do(r.alice, "DELETE", "/v1/devices/20", map[string]string{"reason": "just testing"}); code != 404 {
		t.Errorf("cross-account revoke: %d", code)
	}
	if code, _ := r.do(r.alice, "GET", "/v1/acl", nil); code != 403 {
		t.Errorf("restricted token read the ACL: %d", code)
	}
	if code, body := r.do(r.alice, "GET", "/v1/netmap", nil); code != 200 || strings.Contains(body, "accessible_from") || strings.Contains(body, `"b1"`) {
		t.Errorf("netmap: %d %s", code, body)
	}
	if code, _ := r.do("", "GET", "/v1/devices", nil); code != 401 {
		t.Errorf("anonymous: %d", code)
	}
	if code, _ := r.do(r.agent, "DELETE", "/v1/devices/10", map[string]string{"reason": "agent tries"}); code != 403 {
		t.Errorf("agent without devices:write revoked a device: %d", code)
	}
}

func TestSecretsStayOutOfResponsesAndAudit(t *testing.T) {
	r := newRig(t)
	code, body := r.do(r.admin, "POST", "/v1/pairings", map[string]any{"account": "alice"})
	if code != 201 || !strings.Contains(body, "hskey-auth-SECRETSECRET") {
		t.Fatalf("pairing: %d %s", code, body)
	}
	_, audit := r.do(r.admin, "GET", "/v1/audit", nil)
	if strings.Contains(audit, "SECRETSECRET") {
		t.Errorf("pairing key in audit log: %s", audit)
	}
}

func TestEdgeRefusesPathTricks(t *testing.T) {
	r := newRig(t)
	get := func(p string) string {
		rec := httptest.NewRecorder()
		req := httptest.NewRequest("GET", "http://x"+p, nil)
		r.edge.ServeHTTP(rec, req)
		return rec.Body.String()
	}
	for _, p := range []string{"/key?v=999", "/derp/probe", "/ts2021", "/bootstrap-dns"} {
		if !strings.Contains(get(p), "proxied") {
			t.Errorf("legitimate path %s not proxied", p)
		}
	}
	for _, p := range []string{
		"/derp%2F..%2Fapi/v1/node", "/derp/%2e%2e/api", "/key%2F..%2Fapi", "/ts2021/..%2f..%2fapi", "/derp/..;/api",
		"//api/v1/node", "/derp/../api/v1/node", "/derp//x", "/api/v1/node", "/derp\\..\\api",
	} {
		before := len(r.proxed)
		get(p)
		if len(r.proxed) != before {
			t.Errorf("path %q reached the control core as %v", p, r.proxed[before:])
		}
	}
}

func TestStaleProposalIsNotApplied(t *testing.T) {
	r := newRig(t)
	p1 := map[string]any{"rules": []any{map[string]any{"action": "accept", "src": []string{"account:bob"}, "dst": []any{map[string]string{"to": "account:alice", "ports": "9000"}}}}}
	code, body := r.do(r.agent, "POST", "/v1/acl/proposals", map[string]any{"policy": p1, "why": "bob needs 9000", "by": "bot"})
	if code != 201 || !strings.Contains(body, `bot (token agent)`) {
		t.Fatalf("propose: %d %s", code, body)
	}
	var pr Proposal
	json.Unmarshal([]byte(body), &pr)
	// The owner changes the policy in the meantime.
	if code, b := r.do(r.admin, "PUT", "/v1/acl", map[string]any{"policy": map[string]any{"rules": []any{}}, "reason": "tighten everything"}); code != 200 {
		t.Fatalf("put: %d %s", code, b)
	}
	if code, b := r.do(r.admin, "POST", "/v1/acl/proposals/"+pr.ID+"/approve", map[string]string{"reason": "looks fine"}); code != 409 {
		t.Fatalf("stale approval applied: %d %s", code, b)
	}
	// A fresh proposal against the current policy can be approved, and only once.
	_, body = r.do(r.agent, "POST", "/v1/acl/proposals", map[string]any{"policy": p1, "why": "again"})
	json.Unmarshal([]byte(body), &pr)
	if code, b := r.do(r.admin, "POST", "/v1/acl/proposals/"+pr.ID+"/approve", map[string]string{"reason": "approved by owner"}); code != 200 {
		t.Fatalf("approve: %d %s", code, b)
	}
	if code, _ := r.do(r.admin, "POST", "/v1/acl/proposals/"+pr.ID+"/reject", map[string]string{"reason": "too late"}); code != 409 {
		t.Errorf("a decided proposal was decided again: %d", code)
	}
	if !strings.Contains(r.hs.policy, `"bob@"`) {
		t.Errorf("approved policy not pushed: %s", r.hs.policy)
	}
}

func TestMCPSurvivesHostileArgumentsAndNeverMintsPairings(t *testing.T) {
	r := newRig(t)
	call := func(tok string, body map[string]any) map[string]any {
		b, _ := json.Marshal(body)
		req := httptest.NewRequest("POST", "/mcp", bytes.NewReader(b))
		req.Header.Set("Authorization", "Bearer "+tok)
		rec := httptest.NewRecorder()
		r.api.Routes().ServeHTTP(rec, req)
		var out map[string]any
		json.Unmarshal(rec.Body.Bytes(), &out)
		return out
	}
	for _, args := range []map[string]any{{"id": "1\n2"}, {"id": "../../acl"}, {"id": "10/../../x"}} {
		res := call(r.admin, map[string]any{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": map[string]any{"name": "device", "arguments": args}})
		if res["result"] == nil {
			t.Errorf("args %v: no result (panic?): %v", args, res)
		}
	}
	res := call(r.admin, map[string]any{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": map[string]any{"name": "audit", "arguments": map[string]any{"limit": "5\n"}}})
	if res["result"] == nil {
		t.Errorf("audit limit: %v", res)
	}
	list := call(r.admin, map[string]any{"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
	for _, tl := range list["result"].(map[string]any)["tools"].([]any) {
		if tl.(map[string]any)["name"] == "pairing_create" {
			t.Error("pairing keys must not be returned into an agent's context via MCP")
		}
	}
	// A restricted token's MCP view omits tools that are not account-safe.
	list = call(r.alice, map[string]any{"jsonrpc": "2.0", "id": 3, "method": "tools/list"})
	for _, tl := range list["result"].(map[string]any)["tools"].([]any) {
		if n := tl.(map[string]any)["name"]; n == "acl_get" || n == "audit" {
			t.Errorf("restricted token was offered %v", n)
		}
	}
}

func TestPolicySelectorRejectsIPv4MappedIPv6(t *testing.T) {
	p := policy(t, `{"rules":[{"action":"accept","src":["::ffff:0.0.0.0/0"],"dst":[{"to":"*","ports":"*"}]}]}`)
	if _, errs := p.Render(accts, true); len(errs) == 0 {
		t.Error("IPv4-mapped IPv6 selector accepted")
	}
}

func TestTokenLookupRejectsMalformedBeforeReadingState(t *testing.T) {
	st, _ := OpenStore(t.TempDir())
	_, secret, _ := st.CreateToken("a", Presets["admin"], "")
	for _, bad := range []string{"", "dpl_", "dpl_x_y", "dpl_t1_short", "dpl_t1_" + strings.Repeat("A", 44), "xxx_t1_" + strings.Repeat("A", 43)} {
		if _, ok := st.Authenticate(bad); ok {
			t.Errorf("%q authenticated", bad)
		}
	}
	if _, ok := st.Authenticate(secret); !ok {
		t.Error("valid secret refused")
	}
	// Open-proposal cap.
	for i := 0; i < 50; i++ {
		if _, err := st.AddProposal(Proposal{By: "x", Why: "y", Policy: json.RawMessage(`{}`)}); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := st.AddProposal(Proposal{By: "x", Why: "y", Policy: json.RawMessage(`{}`)}); err == nil {
		t.Error("proposal cap not enforced")
	}
}
