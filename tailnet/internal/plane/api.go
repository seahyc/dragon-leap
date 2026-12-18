package plane

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/url"
	"reflect"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const Version = "0.1.0"

// Server is the product API. It is the only caller of Headscale.
type Server struct {
	cfg   *Config
	st    *Store
	hs    *HS
	sup   *Supervisor
	aclMu sync.Mutex // one policy change at a time: validate, push, store, decide
}

func NewServer(c *Config, st *Store, hs *HS, sup *Supervisor) *Server {
	return &Server{cfg: c, st: st, hs: hs, sup: sup}
}

type ctxKey int

const tokKey ctxKey = 1

type apiError struct {
	Status  int
	Code    string
	Message string
}

func (e *apiError) Error() string { return e.Message }

func errf(status int, code, f string, a ...any) *apiError {
	return &apiError{status, code, fmt.Sprintf(f, a...)}
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

func writeErr(w http.ResponseWriter, err error) {
	var ae *apiError
	if !errors.As(err, &ae) {
		var he *HSError
		switch {
		case errors.As(err, &he) && he.Status == 404:
			ae = errf(404, "not_found", "not found")
		case errors.As(err, &he) && he.Status/100 == 4:
			ae = errf(400, "rejected", "%s", he.Msg)
		default:
			log.Printf("api: upstream error: %v", err)
			ae = errf(502, "upstream", "control core unavailable")
		}
	}
	writeJSON(w, ae.Status, map[string]any{"error": map[string]string{"code": ae.Code, "message": ae.Message}})
}

func decode(r *http.Request, v any) error {
	if r.Body == nil || r.ContentLength == 0 {
		return nil
	}
	dec := json.NewDecoder(http.MaxBytesReader(nil, r.Body, 1<<20))
	if err := dec.Decode(v); err != nil {
		return errf(400, "bad_request", "invalid JSON body: %v", err)
	}
	return nil
}

func tokenOf(r *http.Request) *Token { t, _ := r.Context().Value(tokKey).(*Token); return t }

// guard authenticates and checks a scope. Account-restricted tokens get only the
// scopes listed in accountOK.
func (s *Server) guard(scope string, accountOK bool, h func(w http.ResponseWriter, r *http.Request) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		hdr := r.Header.Get("Authorization")
		secret := strings.TrimPrefix(hdr, "Bearer ")
		tok, ok := s.st.Authenticate(secret)
		if hdr == "" || !strings.HasPrefix(hdr, "Bearer ") || !ok {
			writeErr(w, errf(401, "unauthorized", "missing or invalid bearer token"))
			return
		}
		if !tok.Has(scope) {
			writeErr(w, errf(403, "forbidden", "token %q lacks scope %s", tok.Name, scope))
			return
		}
		if tok.Account != "" && !accountOK {
			writeErr(w, errf(403, "forbidden", "token %q is limited to account %s and cannot use this endpoint", tok.Name, tok.Account))
			return
		}
		if err := h(w, r.WithContext(context.WithValue(r.Context(), tokKey, tok))); err != nil {
			writeErr(w, err)
		}
	}
}

func (s *Server) audit(r *http.Request, action, target, reason string, err error) {
	e := AuditEvent{Actor: tokenOf(r).Name, Action: action, Target: target, Reason: reason, OK: err == nil}
	if err != nil {
		e.Detail = err.Error()
	}
	s.st.Audit(e)
}

func needReason(reason string) error {
	if len(strings.TrimSpace(reason)) < 3 {
		return errf(400, "reason_required", "this change needs a reason (at least a few words); it is recorded in the audit log")
	}
	return nil
}

// ---- model ----

type Device struct {
	ID        string   `json:"id"`
	Name      string   `json:"name"`
	DNSName   string   `json:"dns_name"`
	Account   string   `json:"account"`
	IPs       []string `json:"ips"`
	Online    bool     `json:"online"`
	LastSeen  *string  `json:"last_seen"`
	Tags      []string `json:"tags"`
	CreatedAt string   `json:"created_at"`
	ExpiresAt *string  `json:"expires_at"`
	Routes    struct {
		Advertised []string `json:"advertised"`
		Approved   []string `json:"approved"`
	} `json:"routes"`
	AccessibleFrom []string `json:"accessible_from,omitempty"`
}

func realTime(s string) *string {
	if s == "" || strings.HasPrefix(s, "0001-") {
		return nil
	}
	return &s
}

func (s *Server) device(n HSNode) Device {
	name := n.GivenName
	if name == "" {
		name = n.Name
	}
	d := Device{ID: n.ID, Name: name, DNSName: name + "." + s.cfg.Network.BaseDomain, Account: n.User.Name,
		IPs: n.IPAddresses, Online: n.Online, LastSeen: realTime(n.LastSeen), Tags: n.Tags, CreatedAt: n.CreatedAt, ExpiresAt: realTime(n.Expiry)}
	if d.IPs == nil {
		d.IPs = []string{}
	}
	if d.Tags == nil {
		d.Tags = []string{}
	}
	d.Routes.Advertised, d.Routes.Approved = nz(n.AvailableRoutes), nz(n.ApprovedRoutes)
	return d
}

func nz(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}

func (s *Server) devices(ctx context.Context, account string) ([]Device, error) {
	nodes, err := s.hs.Nodes(ctx)
	if err != nil {
		return nil, err
	}
	out := []Device{}
	for _, n := range nodes {
		if account == "" || n.User.Name == account {
			out = append(out, s.device(n))
		}
	}
	return out, nil
}

func restrict(r *http.Request, want string) (string, error) {
	t := tokenOf(r)
	if t.Account == "" {
		return want, nil
	}
	if want != "" && want != t.Account {
		return "", errf(403, "forbidden", "token is limited to account %s", t.Account)
	}
	return t.Account, nil
}

// ---- routes ----

func (s *Server) Routes() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("GET /v1/health", s.health)
	m.HandleFunc("GET /v1/accounts", s.guard("accounts:read", true, s.listAccounts))
	m.HandleFunc("POST /v1/accounts", s.guard("accounts:write", false, s.createAccount))
	m.HandleFunc("GET /v1/devices", s.guard("devices:read", true, s.listDevices))
	m.HandleFunc("GET /v1/devices/{id}", s.guard("devices:read", true, s.getDevice))
	m.HandleFunc("DELETE /v1/devices/{id}", s.guard("devices:write", true, s.revokeDevice))
	m.HandleFunc("POST /v1/pairings", s.guard("pairing:write", true, s.createPairing))
	m.HandleFunc("GET /v1/pairings", s.guard("pairing:write", true, s.listPairings))
	m.HandleFunc("DELETE /v1/pairings/{id}", s.guard("pairing:write", true, s.revokePairing))
	m.HandleFunc("GET /v1/netmap", s.guard("netmap:read", true, s.netmap))
	m.HandleFunc("GET /v1/acl", s.guard("acl:read", false, s.getACL))
	m.HandleFunc("POST /v1/acl/validate", s.guard("acl:read", false, s.validateACL))
	m.HandleFunc("PUT /v1/acl", s.guard("acl:write", false, s.putACL))
	m.HandleFunc("POST /v1/acl/proposals", s.guard("acl:propose", false, s.proposeACL))
	m.HandleFunc("GET /v1/acl/proposals", s.guard("acl:read", false, s.listProposals))
	m.HandleFunc("POST /v1/acl/proposals/{id}/approve", s.guard("acl:write", false, s.decide("approved")))
	m.HandleFunc("POST /v1/acl/proposals/{id}/reject", s.guard("acl:write", false, s.decide("rejected")))
	m.HandleFunc("GET /v1/derp-map", s.guard("derp:read", true, s.derpMap))
	m.HandleFunc("GET /v1/audit", s.guard("audit:read", false, s.auditLog))
	m.HandleFunc("GET /v1/tokens", s.guard("tokens:admin", false, s.listTokens))
	m.HandleFunc("POST /v1/tokens", s.guard("tokens:admin", false, s.createToken))
	m.HandleFunc("DELETE /v1/tokens/{id}", s.guard("tokens:admin", false, s.deleteToken))
	m.HandleFunc("POST /mcp", s.mcp(m))
	return m
}

func (s *Server) health(w http.ResponseWriter, r *http.Request) {
	hs := "down"
	if s.sup.Up() {
		ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
		defer cancel()
		if s.hs.Health(ctx) == nil {
			hs = "up"
		}
	}
	st := 200
	if hs != "up" {
		st = 503
	}
	writeJSON(w, st, map[string]any{"ok": hs == "up", "plane": "up", "headscale": hs, "version": Version})
}

func (s *Server) accountMap(ctx context.Context) (map[string]HSUser, error) {
	us, err := s.hs.Users(ctx)
	if err != nil {
		return nil, err
	}
	m := map[string]HSUser{}
	for _, u := range us {
		m[u.Name] = u
	}
	return m, nil
}

func (s *Server) listAccounts(w http.ResponseWriter, r *http.Request) error {
	users, err := s.accountMap(r.Context())
	if err != nil {
		return err
	}
	devs, err := s.devices(r.Context(), "")
	if err != nil {
		return err
	}
	cnt := map[string]int{}
	for _, d := range devs {
		cnt[d.Account]++
	}
	only, _ := restrict(r, "")
	out := []map[string]any{}
	for _, n := range sortedKeys(users) {
		if only == "" || only == n {
			out = append(out, map[string]any{"name": n, "device_count": cnt[n], "created_at": users[n].CreatedAt})
		}
	}
	writeJSON(w, 200, map[string]any{"accounts": out})
	return nil
}

func (s *Server) createAccount(w http.ResponseWriter, r *http.Request) error {
	var in struct{ Name, Reason string }
	if err := decode(r, &in); err != nil {
		return err
	}
	if !nameRe.MatchString(in.Name) {
		return errf(400, "bad_request", "account name must match %s", nameRe)
	}
	users, err := s.accountMap(r.Context())
	if err != nil {
		return err
	}
	if _, ok := users[in.Name]; ok {
		writeJSON(w, 200, map[string]any{"name": in.Name, "created": false})
		return nil
	}
	_, err = s.hs.CreateUser(r.Context(), in.Name)
	s.audit(r, "account.create", in.Name, in.Reason, err)
	if err != nil {
		return err
	}
	if err := s.ReconcilePolicy(r.Context()); err != nil {
		return errf(502, "upstream", "account created but the policy refresh failed: %v", err)
	}
	writeJSON(w, 201, map[string]any{"name": in.Name, "created": true})
	return nil
}

func (s *Server) listDevices(w http.ResponseWriter, r *http.Request) error {
	acct, err := restrict(r, r.URL.Query().Get("account"))
	if err != nil {
		return err
	}
	devs, err := s.devices(r.Context(), acct)
	if err != nil {
		return err
	}
	writeJSON(w, 200, map[string]any{"devices": devs})
	return nil
}

var idRe = regexp.MustCompile(`^\d{1,18}$`)

func (s *Server) ownedNode(r *http.Request) (HSNode, error) {
	id := r.PathValue("id")
	if !idRe.MatchString(id) {
		return HSNode{}, errf(400, "bad_request", "device id must be a number")
	}
	n, err := s.hs.Node(r.Context(), id)
	if err != nil {
		return n, err
	}
	if t := tokenOf(r); t.Account != "" && t.Account != n.User.Name {
		return n, errf(404, "not_found", "not found") // do not reveal other accounts' devices
	}
	return n, nil
}

func (s *Server) getDevice(w http.ResponseWriter, r *http.Request) error {
	n, err := s.ownedNode(r)
	if err != nil {
		return err
	}
	writeJSON(w, 200, s.device(n))
	return nil
}

func (s *Server) revokeDevice(w http.ResponseWriter, r *http.Request) error {
	var in struct{ Reason string }
	if err := decode(r, &in); err != nil {
		return err
	}
	if err := needReason(in.Reason); err != nil {
		return err
	}
	n, err := s.ownedNode(r)
	if err != nil {
		return err
	}
	err = s.hs.DeleteNode(r.Context(), n.ID)
	s.audit(r, "device.revoke", n.ID+" "+n.Name, in.Reason, err)
	if err != nil {
		return err
	}
	writeJSON(w, 200, map[string]any{"revoked": n.ID, "name": n.Name})
	return nil
}

// ---- pairing ----

var tagRe = regexp.MustCompile(`^tag:[a-z][a-z0-9-]{1,31}$`)

func (s *Server) createPairing(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Account, TTL, Hostname string
		Tags                   []string
		Reason                 string
	}
	if err := decode(r, &in); err != nil {
		return err
	}
	acct, err := restrict(r, in.Account)
	if err != nil {
		return err
	}
	if acct == "" {
		return errf(400, "bad_request", "account is required")
	}
	ttl := s.cfg.DefaultTTL()
	if in.TTL != "" {
		if ttl, err = parseDur(in.TTL); err != nil || ttl <= 0 {
			return errf(400, "bad_request", "ttl %q is not a duration like 10m", in.TTL)
		}
	}
	if ttl > s.cfg.MaxTTL() {
		return errf(400, "ttl_too_long", "ttl %s exceeds the maximum %s", ttl, s.cfg.MaxTTL())
	}
	if len(in.Tags) > 0 {
		// A tagged device takes on every grant of its tag, across accounts, so only an
		// unrestricted token may mint one, and only for a tag the policy defines.
		if t := tokenOf(r); t.Account != "" {
			return errf(403, "forbidden", "token %q is limited to account %s and cannot create tagged pairings", t.Name, t.Account)
		}
		cur, _, err := s.currentPolicy()
		if err != nil {
			return err
		}
		for _, t := range in.Tags {
			if !tagRe.MatchString(t) {
				return errf(400, "bad_request", "tag %q must look like tag:server", t)
			}
			if _, ok := cur.TagOwners[t]; !ok {
				return errf(400, "bad_request", "tag %s has no entry in the policy's tag_owners", t)
			}
		}
	}
	users, err := s.accountMap(r.Context())
	if err != nil {
		return err
	}
	u, ok := users[acct]
	if !ok {
		return errf(404, "no_account", "no such account %q", acct)
	}
	exp := time.Now().Add(ttl)
	k, err := s.hs.CreatePreAuthKey(r.Context(), u.ID, exp, in.Tags)
	s.audit(r, "pairing.create", fmt.Sprintf("%s for %s", k.ID, acct), in.Reason, err)
	if err != nil {
		return err
	}
	srv := s.cfg.Server.PublicURL
	writeJSON(w, 201, map[string]any{
		"id": k.ID, "account": acct, "expires_at": exp.UTC().Format(time.RFC3339), "single_use": true, "tags": nz(in.Tags),
		"login_server": srv, "key": k.Key,
		"uri":        "dragonleap://pair?server=" + url.QueryEscape(srv) + "&key=" + url.QueryEscape(k.Key),
		"up_command": "dragonctl up --server " + srv + " --key-file KEYFILE",
	})
	return nil
}

func parseDur(s string) (time.Duration, error) {
	if strings.HasSuffix(s, "d") {
		n, err := strconv.Atoi(strings.TrimSuffix(s, "d"))
		return time.Duration(n) * 24 * time.Hour, err
	}
	return time.ParseDuration(s)
}

func (s *Server) listPairings(w http.ResponseWriter, r *http.Request) error {
	acct, err := restrict(r, r.URL.Query().Get("account"))
	if err != nil {
		return err
	}
	keys, err := s.hs.PreAuthKeys(r.Context())
	if err != nil {
		return err
	}
	out := []map[string]any{}
	for _, k := range keys {
		if acct != "" && k.User.Name != acct {
			continue
		}
		exp, _ := time.Parse(time.RFC3339, k.Expiration)
		out = append(out, map[string]any{"id": k.ID, "account": k.User.Name, "used": k.Used, "single_use": !k.Reusable,
			"expires_at": k.Expiration, "expired": !exp.IsZero() && exp.Before(time.Now()), "tags": nz(k.ACLTags), "key_prefix": redact(k.Key)})
	}
	writeJSON(w, 200, map[string]any{"pairings": out})
	return nil
}

func redact(k string) string {
	if i := strings.Index(k, "*"); i > 0 {
		return k[:i] + "***"
	}
	if len(k) > 12 {
		return k[:12] + "***"
	}
	return "***"
}

func (s *Server) revokePairing(w http.ResponseWriter, r *http.Request) error {
	var in struct{ Reason string }
	if err := decode(r, &in); err != nil {
		return err
	}
	if err := needReason(in.Reason); err != nil {
		return err
	}
	id := r.PathValue("id")
	keys, err := s.hs.PreAuthKeys(r.Context())
	if err != nil {
		return err
	}
	for _, k := range keys {
		if k.ID == id {
			if t := tokenOf(r); t.Account != "" && t.Account != k.User.Name {
				break
			}
			err := s.hs.ExpirePreAuthKey(r.Context(), id)
			s.audit(r, "pairing.revoke", id, in.Reason, err)
			if err != nil {
				return err
			}
			writeJSON(w, 200, map[string]any{"revoked": id})
			return nil
		}
	}
	return errf(404, "not_found", "no such pairing")
}

// ---- netmap ----

func (s *Server) netmap(w http.ResponseWriter, r *http.Request) error {
	acct, err := restrict(r, r.URL.Query().Get("account"))
	if err != nil {
		return err
	}
	all, err := s.devices(r.Context(), "")
	if err != nil {
		return err
	}
	var accessible map[string][]string
	if acct == "" { // only the plane-wide view can say who reaches whom
		accessible = s.accessibility(r.Context(), all)
	}
	out := []Device{}
	for _, d := range all {
		if acct == "" || d.Account == acct {
			if accessible != nil {
				d.AccessibleFrom = nz(accessible[d.ID])
			}
			out = append(out, d)
		}
	}
	writeJSON(w, 200, map[string]any{"base_domain": s.cfg.Network.BaseDomain, "generated_at": time.Now().UTC().Format(time.RFC3339), "devices": out})
	return nil
}

// accessibility evaluates the rendered policy: device S can reach device D if some rule's src
// matches S and its dst matches D (on at least one port). Returns nil if it cannot be computed.
func (s *Server) accessibility(ctx context.Context, devs []Device) map[string][]string {
	raw, err := s.hs.Policy(ctx)
	if err != nil || raw == "" {
		return nil
	}
	var pol struct {
		Groups map[string][]string `json:"groups"`
		ACLs   []struct {
			Src []string `json:"src"`
			Dst []string `json:"dst"`
		} `json:"acls"`
	}
	if json.Unmarshal([]byte(raw), &pol) != nil {
		return nil
	}
	match := func(sel string, d Device) bool {
		switch {
		case sel == "*":
			return true
		case strings.HasSuffix(sel, "@"):
			return len(d.Tags) == 0 && d.Account == strings.TrimSuffix(sel, "@")
		case strings.HasPrefix(sel, "group:"):
			for _, m := range pol.Groups[sel] {
				if len(d.Tags) == 0 && d.Account == strings.TrimSuffix(m, "@") {
					return true
				}
			}
		case strings.HasPrefix(sel, "tag:"):
			return contains(d.Tags, sel)
		default:
			if _, cidr, err := net.ParseCIDR(sel); err == nil {
				for _, ip := range d.IPs {
					if cidr.Contains(net.ParseIP(ip)) {
						return true
					}
				}
			} else {
				return contains(d.IPs, sel)
			}
		}
		return false
	}
	res := map[string][]string{}
	for _, a := range pol.ACLs {
		for _, dst := range a.Dst {
			sel := dst
			if i := strings.LastIndex(dst, ":"); i > 0 {
				sel = dst[:i]
			}
			for _, d := range devs {
				if !match(sel, d) {
					continue
				}
				for _, src := range devs {
					if src.ID != d.ID && anyMatch(a.Src, src, match) && !contains(res[d.ID], src.ID) {
						res[d.ID] = append(res[d.ID], src.ID)
					}
				}
			}
		}
	}
	return res
}

func anyMatch(sels []string, d Device, m func(string, Device) bool) bool {
	for _, s := range sels {
		if m(s, d) {
			return true
		}
	}
	return false
}

// ---- ACL ----

func (s *Server) currentPolicy() (*Policy, *ACLState, error) {
	st, err := s.st.ACL()
	if err != nil {
		return nil, nil, err
	}
	if st == nil {
		return &Policy{Rules: []Rule{}}, nil, nil
	}
	p, err := DecodePolicy(st.Policy)
	return p, st, err
}

func (s *Server) render(ctx context.Context, p *Policy) (map[string]any, []string, error) {
	users, err := s.accountMap(ctx)
	if err != nil {
		return nil, nil, err
	}
	acct := map[string]bool{}
	for n := range users {
		acct[n] = true
	}
	doc, errs := p.Render(acct, s.cfg.ACL.SameAccountAllow)
	return doc, errs, nil
}

// ReconcilePolicy pushes the stored policy (or just the baseline) to Headscale if it differs.
// Run at startup and whenever an account appears, so a new account is never allow-all.
func (s *Server) ReconcilePolicy(ctx context.Context) error {
	p, _, err := s.currentPolicy()
	if err != nil {
		return err
	}
	doc, errs, err := s.render(ctx, p)
	if err != nil {
		return err
	}
	if len(errs) > 0 {
		return fmt.Errorf("stored policy no longer validates: %s", strings.Join(errs, "; "))
	}
	return s.pushPolicy(ctx, doc, false)
}

func (s *Server) pushPolicy(ctx context.Context, doc map[string]any, force bool) error {
	b, _ := json.Marshal(doc)
	if !force {
		if cur, err := s.hs.Policy(ctx); err == nil && cur != "" {
			var a, c any
			if json.Unmarshal(b, &a) == nil && json.Unmarshal([]byte(cur), &c) == nil && reflect.DeepEqual(a, c) {
				return nil
			}
		}
	}
	if err := s.hs.CheckPolicy(ctx, string(b)); err != nil {
		return err
	}
	return s.hs.SetPolicy(ctx, string(b))
}

func (s *Server) getACL(w http.ResponseWriter, r *http.Request) error {
	p, st, err := s.currentPolicy()
	if err != nil {
		return err
	}
	doc, _, err := s.render(r.Context(), p)
	if err != nil {
		return err
	}
	out := map[string]any{"policy": p, "rendered": doc, "updated_at": nil, "updated_by": nil}
	if st != nil {
		out["updated_at"], out["updated_by"] = st.UpdatedAt, st.UpdatedBy
	}
	writeJSON(w, 200, out)
	return nil
}

type policyIn struct {
	Policy json.RawMessage `json:"policy"`
	Reason string          `json:"reason"`
	Why    string          `json:"why"`
	By     string          `json:"by"`
}

// validate returns the typed policy and the rendered document, or the list of problems.
func (s *Server) validate(ctx context.Context, raw json.RawMessage) (*Policy, map[string]any, []string, error) {
	if len(raw) == 0 {
		return nil, nil, nil, errf(400, "bad_request", "policy is required")
	}
	p, err := DecodePolicy(raw)
	if err != nil {
		return nil, nil, []string{err.Error()}, nil
	}
	doc, errs, err := s.render(ctx, p)
	if err != nil {
		return nil, nil, nil, err
	}
	if len(errs) == 0 {
		b, _ := json.Marshal(doc)
		if err := s.hs.CheckPolicy(ctx, string(b)); err != nil {
			var he *HSError
			if errors.As(err, &he) && he.Status/100 == 4 {
				errs = append(errs, "control core rejected the policy: "+he.Msg)
			} else {
				return nil, nil, nil, err
			}
		}
	}
	return p, doc, errs, nil
}

func (s *Server) validateACL(w http.ResponseWriter, r *http.Request) error {
	var in policyIn
	if err := decode(r, &in); err != nil {
		return err
	}
	_, doc, errs, err := s.validate(r.Context(), in.Policy)
	if err != nil {
		return err
	}
	writeJSON(w, 200, map[string]any{"ok": len(errs) == 0, "errors": nz(errs), "rendered": doc})
	return nil
}

func (s *Server) apply(ctx context.Context, raw json.RawMessage, actor string) error {
	s.aclMu.Lock()
	defer s.aclMu.Unlock()
	return s.applyLocked(ctx, raw, actor)
}

func (s *Server) applyLocked(ctx context.Context, raw json.RawMessage, actor string) error {
	p, doc, errs, err := s.validate(ctx, raw)
	if err != nil {
		return err
	}
	if len(errs) > 0 {
		return errf(400, "invalid_policy", "%s", strings.Join(errs, "; "))
	}
	if err := s.pushPolicy(ctx, doc, true); err != nil {
		return err
	}
	b, _ := json.Marshal(p)
	return s.st.SetACL(b, actor)
}

func (s *Server) putACL(w http.ResponseWriter, r *http.Request) error {
	var in policyIn
	if err := decode(r, &in); err != nil {
		return err
	}
	if err := needReason(in.Reason); err != nil {
		return err
	}
	err := s.apply(r.Context(), in.Policy, tokenOf(r).Name)
	s.audit(r, "acl.apply", "policy", in.Reason, err)
	if err != nil {
		return err
	}
	writeJSON(w, 200, map[string]any{"applied": true})
	return nil
}

func (s *Server) proposeACL(w http.ResponseWriter, r *http.Request) error {
	var in policyIn
	if err := decode(r, &in); err != nil {
		return err
	}
	if err := needReason(in.Why); err != nil {
		return errf(400, "reason_required", "a proposal needs a why: the evidence for the change")
	}
	p, _, errs, err := s.validate(r.Context(), in.Policy)
	if err != nil {
		return err
	}
	if len(errs) > 0 {
		return errf(400, "invalid_policy", "%s", strings.Join(errs, "; "))
	}
	if len(in.Why) > 2000 || len(in.Policy) > 64<<10 {
		return errf(400, "too_large", "why is limited to 2000 characters and the policy to 64 KiB")
	}
	cur, curState, _ := s.currentPolicy()
	// The recorded proposer is the token; a free-text label is shown only next to it.
	by := tokenOf(r).Name
	if in.By != "" {
		by = in.By + " (token " + tokenOf(r).Name + ")"
	}
	base := ""
	if curState != nil {
		base = curState.UpdatedAt.Format(time.RFC3339Nano)
	}
	raw, _ := json.Marshal(p)
	pr, err := s.st.AddProposal(Proposal{By: by, Why: in.Why, Policy: raw, Summary: Summary(cur, p), Base: base})
	s.audit(r, "acl.propose", pr.ID, in.Why, err)
	if err != nil {
		return err
	}
	writeJSON(w, 201, pr)
	return nil
}

func (s *Server) listProposals(w http.ResponseWriter, r *http.Request) error {
	ps, err := s.st.Proposals()
	if err != nil {
		return err
	}
	if ps == nil {
		ps = []Proposal{}
	}
	writeJSON(w, 200, map[string]any{"proposals": ps})
	return nil
}

func (s *Server) decide(status string) func(http.ResponseWriter, *http.Request) error {
	return func(w http.ResponseWriter, r *http.Request) error {
		var in struct{ Reason string }
		if err := decode(r, &in); err != nil {
			return err
		}
		if err := needReason(in.Reason); err != nil {
			return err
		}
		id := r.PathValue("id")
		s.aclMu.Lock()
		defer s.aclMu.Unlock()
		ps, err := s.st.Proposals()
		if err != nil {
			return err
		}
		var found *Proposal
		for i := range ps {
			if ps[i].ID == id {
				found = &ps[i]
			}
		}
		if found == nil {
			return errf(404, "not_found", "no such proposal")
		}
		if found.Status != "open" {
			return errf(409, "conflict", "proposal %s is already %s", id, found.Status)
		}
		if status == "approved" {
			if cur, _ := s.st.ACL(); (cur == nil && found.Base != "") || (cur != nil && cur.UpdatedAt.Format(time.RFC3339Nano) != found.Base) {
				err := errf(409, "stale", "the policy changed after this was proposed; ask for a new proposal")
				s.audit(r, "acl.approve", id, in.Reason, err)
				return err
			}
			if err := s.applyLocked(r.Context(), found.Policy, tokenOf(r).Name+" (approved "+id+")"); err != nil {
				s.audit(r, "acl.approve", id, in.Reason, err)
				return err
			}
		}
		pr, err := s.st.Decide(id, status, tokenOf(r).Name)
		s.audit(r, "acl."+strings.TrimSuffix(status, "d"), id, in.Reason, err)
		if err != nil {
			return err
		}
		writeJSON(w, 200, pr)
		return nil
	}
}

// ---- DERP, audit, tokens ----

func (s *Server) derpMap(w http.ResponseWriter, r *http.Request) error {
	writeJSON(w, 200, map[string]any{"regions": EffectiveDERPMap(s.cfg)})
	return nil
}

func (s *Server) auditLog(w http.ResponseWriter, r *http.Request) error {
	n, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if n <= 0 || n > 1000 {
		n = 100
	}
	ev, err := s.st.AuditTail(n)
	if err != nil {
		return err
	}
	writeJSON(w, 200, map[string]any{"events": ev})
	return nil
}

func (s *Server) listTokens(w http.ResponseWriter, r *http.Request) error {
	ts, err := s.st.Tokens()
	if err != nil {
		return err
	}
	out := []map[string]any{}
	for _, t := range ts {
		out = append(out, map[string]any{"id": t.ID, "name": t.Name, "scopes": t.Scopes, "account": t.Account, "created_at": t.CreatedAt})
	}
	writeJSON(w, 200, map[string]any{"tokens": out})
	return nil
}

func (s *Server) createToken(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Name, Preset, Account, Reason string
		Scopes                        []string
	}
	if err := decode(r, &in); err != nil {
		return err
	}
	scopes := in.Scopes
	if in.Preset != "" {
		p, ok := Presets[in.Preset]
		if !ok {
			return errf(400, "bad_request", "unknown preset %q", in.Preset)
		}
		scopes = p
	}
	if len(scopes) == 0 {
		return errf(400, "bad_request", "give scopes or a preset")
	}
	tok, secret, err := s.st.CreateToken(in.Name, scopes, in.Account)
	s.audit(r, "token.create", in.Name, in.Reason, err)
	if err != nil {
		return errf(400, "bad_request", "%v", err)
	}
	writeJSON(w, 201, map[string]any{"id": tok.ID, "name": tok.Name, "scopes": tok.Scopes, "account": tok.Account, "token": secret})
	return nil
}

func (s *Server) deleteToken(w http.ResponseWriter, r *http.Request) error {
	var in struct{ Reason string }
	if err := decode(r, &in); err != nil {
		return err
	}
	if err := needReason(in.Reason); err != nil {
		return err
	}
	err := s.st.DeleteToken(r.PathValue("id"))
	s.audit(r, "token.delete", r.PathValue("id"), in.Reason, err)
	if errors.Is(err, errNotFound) {
		return errf(404, "not_found", "no such token")
	}
	if err != nil {
		return err
	}
	writeJSON(w, 200, map[string]any{"deleted": r.PathValue("id")})
	return nil
}
