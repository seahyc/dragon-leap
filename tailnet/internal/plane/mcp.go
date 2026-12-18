package plane

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
)

// MCP over HTTP: JSON-RPC 2.0 on POST /mcp with the same bearer token as the REST API. Each tool
// is a thin call into the REST handlers, so scopes, account limits and audit apply unchanged.
// tools/list shows a token only the tools its scopes allow.
type tool struct {
	Name, Desc, Method, Path, Scope string
	Props                           map[string]any
	Required                        []string
	PathArg                         string // name of the argument substituted into {id}
	Query                           []string
}

var s_ = map[string]any{"type": "string"}

var tools = []tool{
	{Name: "accounts", Desc: "List accounts (tailnet owners) and their device counts.", Method: "GET", Path: "/v1/accounts", Scope: "accounts:read"},
	{Name: "devices", Desc: "List devices with name, MagicDNS name, addresses, online state and tags. Optional account filter.", Method: "GET", Path: "/v1/devices", Scope: "devices:read",
		Props: map[string]any{"account": s_}, Query: []string{"account"}},
	{Name: "device", Desc: "One device by id.", Method: "GET", Path: "/v1/devices/{id}", Scope: "devices:read", Props: map[string]any{"id": s_}, Required: []string{"id"}, PathArg: "id"},
	{Name: "netmap", Desc: "Agent view of the network: every device plus which other devices the policy lets reach it.", Method: "GET", Path: "/v1/netmap", Scope: "netmap:read",
		Props: map[string]any{"account": s_}, Query: []string{"account"}},
	{Name: "acl_get", Desc: "The current typed ACL policy and what it renders to.", Method: "GET", Path: "/v1/acl", Scope: "acl:read"},
	{Name: "acl_validate", Desc: "Dry-run a typed policy: errors, and the rendered document. Changes nothing.", Method: "POST", Path: "/v1/acl/validate", Scope: "acl:read",
		Props: map[string]any{"policy": map[string]any{"type": "object"}}, Required: []string{"policy"}},
	{Name: "acl_proposals", Desc: "ACL proposals waiting for a decision, and past ones.", Method: "GET", Path: "/v1/acl/proposals", Scope: "acl:read"},
	{Name: "acl_propose", Desc: "Propose a new ACL policy with the evidence. Nothing changes until a human approves it.", Method: "POST", Path: "/v1/acl/proposals", Scope: "acl:propose",
		Props: map[string]any{"policy": map[string]any{"type": "object"}, "why": s_, "by": s_}, Required: []string{"policy", "why"}},
	{Name: "derp_map", Desc: "The relay (DERP) regions clients use, embedded region plus extra regions.", Method: "GET", Path: "/v1/derp-map", Scope: "derp:read"},
	{Name: "audit", Desc: "Recent control-plane changes: who, what, why. Newest first.", Method: "GET", Path: "/v1/audit", Scope: "audit:read", Props: map[string]any{"limit": map[string]any{"type": "integer"}}, Query: []string{"limit"}},
	{Name: "device_revoke", Desc: "Revoke a device: it leaves every netmap. Needs a reason. Only when the user asked.", Method: "DELETE", Path: "/v1/devices/{id}", Scope: "devices:write",
		Props: map[string]any{"id": s_, "reason": s_}, Required: []string{"id", "reason"}, PathArg: "id"},
	{Name: "acl_apply", Desc: "Apply an ACL policy now. Needs a reason. Agents should use acl_propose instead.", Method: "PUT", Path: "/v1/acl", Scope: "acl:write",
		Props: map[string]any{"policy": map[string]any{"type": "object"}, "reason": s_}, Required: []string{"policy", "reason"}},
}

type rpcReq struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

func (s *Server) mcp(api http.Handler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		hdr := r.Header.Get("Authorization")
		tok, ok := s.st.Authenticate(strings.TrimPrefix(hdr, "Bearer "))
		if !ok {
			writeErr(w, errf(401, "unauthorized", "missing or invalid bearer token"))
			return
		}
		var req rpcReq
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
			writeJSON(w, 200, rpcErr(nil, -32700, "parse error"))
			return
		}
		reply := func(result any) { writeJSON(w, 200, map[string]any{"jsonrpc": "2.0", "id": req.ID, "result": result}) }
		switch req.Method {
		case "initialize":
			reply(map[string]any{"protocolVersion": "2025-06-18", "capabilities": map[string]any{"tools": map[string]any{}},
				"serverInfo": map[string]any{"name": "dragonplane", "version": Version}})
		case "ping":
			reply(map[string]any{})
		case "tools/list":
			list := []map[string]any{}
			for _, t := range tools {
				if tok.Has(t.Scope) && (tok.Account == "" || t.accountSafe()) {
					list = append(list, map[string]any{"name": t.Name, "description": t.Desc,
						"inputSchema": map[string]any{"type": "object", "properties": nilProps(t.Props), "required": nilReq(t.Required)}})
				}
			}
			reply(map[string]any{"tools": list})
		case "tools/call":
			var p struct {
				Name string
				Args map[string]any `json:"arguments"`
			}
			json.Unmarshal(req.Params, &p)
			for _, t := range tools {
				if t.Name == p.Name {
					reply(s.callTool(api, hdr, t, p.Args))
					return
				}
			}
			writeJSON(w, 200, rpcErr(req.ID, -32602, "unknown tool"))
		default:
			if strings.HasPrefix(req.Method, "notifications/") {
				w.WriteHeader(http.StatusAccepted)
				return
			}
			writeJSON(w, 200, rpcErr(req.ID, -32601, "method not found"))
		}
	}
}

func (t tool) accountSafe() bool {
	return t.Scope == "devices:read" || t.Scope == "netmap:read" || t.Scope == "pairing:write" || t.Scope == "devices:write" || t.Scope == "accounts:read" || t.Scope == "derp:read"
}

func nilProps(m map[string]any) map[string]any {
	if m == nil {
		return map[string]any{}
	}
	return m
}
func nilReq(r []string) []string {
	if r == nil {
		return []string{}
	}
	return r
}

func rpcErr(id json.RawMessage, code int, msg string) map[string]any {
	return map[string]any{"jsonrpc": "2.0", "id": id, "error": map[string]any{"code": code, "message": msg}}
}

func (s *Server) callTool(api http.Handler, auth string, t tool, args map[string]any) map[string]any {
	path := t.Path
	body := map[string]any{}
	for k, v := range args {
		body[k] = v
	}
	if t.PathArg != "" {
		id, _ := args[t.PathArg].(string)
		path = strings.Replace(path, "{"+t.PathArg+"}", url.PathEscape(id), 1)
		delete(body, t.PathArg)
	}
	var rd io.Reader
	if t.Method != "GET" {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	} else if len(t.Query) > 0 {
		q := []string{}
		for _, k := range t.Query {
			if v, ok := args[k]; ok {
				q = append(q, k+"="+url.QueryEscape(toStr(v)))
			}
		}
		if len(q) > 0 {
			path += "?" + strings.Join(q, "&")
		}
	}
	req, err := http.NewRequest(t.Method, path, rd)
	if err != nil {
		return map[string]any{"isError": true, "content": []map[string]any{{"type": "text", "text": "invalid arguments"}}}
	}
	req.Header.Set("Authorization", auth)
	rec := httptest.NewRecorder()
	api.ServeHTTP(rec, req)
	out := rec.Body.String()
	return map[string]any{"isError": rec.Code/100 != 2, "content": []map[string]any{{"type": "text", "text": out}}}
}

func toStr(v any) string {
	if s, ok := v.(string); ok {
		return s
	}
	b, _ := json.Marshal(v)
	return string(b)
}
