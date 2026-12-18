package dragond

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"time"
)

type API struct {
	d  *Daemon
	ps *ProposalStore
}

func NewAPI(d *Daemon) *API { return &API{d: d, ps: NewProposalStore(d.cfg.StateDir)} }

func reply(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

func fail(w http.ResponseWriter, err error) {
	var ae *ActionError
	status := 500
	if errors.As(err, &ae) {
		status = ae.Status
	}
	code := map[int]string{400: "bad_request", 404: "not_found", 409: "conflict", 502: "engine_error", 503: "unavailable"}[status]
	if code == "" {
		code = "internal"
	}
	reply(w, status, map[string]any{"error": map[string]string{"code": code, "message": err.Error()}})
}

// Handler serves the full API. With agentOnly it serves only what an agent may use: read
// everything, ping, and propose. It cannot change the device or decide a proposal.
func (a *API) Handler(agentOnly bool) http.Handler {
	m := http.NewServeMux()
	h := func(f func(r *http.Request) (any, error)) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			ctx, cancel := context.WithTimeout(r.Context(), 60*time.Second)
			defer cancel()
			v, err := f(r.WithContext(ctx))
			if err != nil {
				fail(w, err)
				return
			}
			reply(w, 200, v)
		}
	}
	body := func(r *http.Request, v any) error {
		if r.Body == nil || r.ContentLength == 0 {
			return nil
		}
		if err := json.NewDecoder(http.MaxBytesReader(nil, r.Body, 1<<20)).Decode(v); err != nil {
			return bad("invalid JSON body: %v", err)
		}
		return nil
	}
	reg := func(pattern string, f http.HandlerFunc) {
		if !agentOnly {
			m.HandleFunc(pattern, f)
		}
	}
	m.HandleFunc("GET /v1/status", h(func(r *http.Request) (any, error) { return a.d.Status(r.Context()), nil }))
	m.HandleFunc("GET /v1/doctor", h(func(r *http.Request) (any, error) { return a.d.Doctor(r.Context()), nil }))
	m.HandleFunc("GET /v1/netmap", h(func(r *http.Request) (any, error) {
		st := a.d.Status(r.Context())
		return map[string]any{"self": st.Self, "peers": st.Peers}, nil
	}))
	m.HandleFunc("GET /v1/version", h(func(r *http.Request) (any, error) {
		st := a.d.Status(r.Context())
		return map[string]string{"dragond": Version, "engine": st.Engine.Version}, nil
	}))
	reg("POST /v1/up", h(func(r *http.Request) (any, error) {
		var in UpRequest
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return a.d.Up(r.Context(), in)
	}))
	reg("POST /v1/down", h(func(r *http.Request) (any, error) { return a.d.Down(r.Context()) }))
	reg("POST /v1/logout", h(func(r *http.Request) (any, error) { return a.d.Logout(r.Context()) }))
	m.HandleFunc("POST /v1/ping", h(func(r *http.Request) (any, error) {
		var in struct{ Peer string }
		if err := body(r, &in); err != nil {
			return nil, err
		}
		if in.Peer == "" {
			return nil, bad("peer is required")
		}
		return a.d.Ping(r.Context(), in.Peer)
	}))
	reg("POST /v1/exit", h(func(r *http.Request) (any, error) {
		var in struct{ Peer string }
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return a.d.Exit(r.Context(), in.Peer)
	}))
	m.HandleFunc("POST /v1/proposals", h(func(r *http.Request) (any, error) {
		var in Proposal
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return a.ps.Add(Proposal{Kind: in.Kind, Value: in.Value, Why: in.Why, By: in.By})
	}))
	m.HandleFunc("GET /v1/proposals", h(func(r *http.Request) (any, error) {
		return map[string]any{"proposals": a.ps.List()}, nil
	}))
	reg("POST /v1/proposals/{id}/answer", h(func(r *http.Request) (any, error) {
		var in struct{ Answer string }
		if err := body(r, &in); err != nil {
			return nil, err
		}
		return a.ps.Answer(r.Context(), r.PathValue("id"), in.Answer, func(p Proposal) error {
			var err error
			if p.Kind == "exit" {
				_, err = a.d.Exit(r.Context(), p.Value)
			} else {
				_, err = a.d.AdvertiseRoutes(r.Context(), p.Value)
			}
			return err
		})
	}))
	return m
}

// Listen opens the unix socket. Filesystem permissions are the authentication: the directory
// is 0750 and the socket 0660 with the configured group (root-only if none).
func (a *API) Listen() (net.Listener, error) { return a.listen(a.d.cfg.API.Socket) }

func (a *API) listen(sock string) (net.Listener, error) {
	dir := filepath.Dir(sock)
	if err := os.MkdirAll(dir, 0o750); err != nil {
		return nil, err
	}
	os.Remove(sock)
	l, err := net.Listen("unix", sock)
	if err != nil {
		return nil, err
	}
	mode := os.FileMode(0o600)
	if g := a.d.cfg.API.Group; g != "" {
		gr, err := user.LookupGroup(g)
		if err != nil {
			l.Close()
			return nil, fmt.Errorf("api.group: %w", err)
		}
		gid, _ := strconv.Atoi(gr.Gid)
		if err := os.Chown(sock, -1, gid); err != nil {
			l.Close()
			return nil, err
		}
		os.Chown(dir, -1, gid)
		mode = 0o660
	}
	if err := os.Chmod(sock, mode); err != nil {
		l.Close()
		return nil, err
	}
	return l, nil
}

// ListenAgent opens the optional agent socket, or returns nil if none is configured.
func (a *API) ListenAgent() (net.Listener, error) {
	if a.d.cfg.API.AgentSocket == "" {
		return nil, nil
	}
	return a.listen(a.d.cfg.API.AgentSocket)
}

func (a *API) Serve(ctx context.Context, l net.Listener, agentOnly bool) error {
	srv := &http.Server{Handler: a.Handler(agentOnly), ReadHeaderTimeout: 10 * time.Second}
	go func() {
		<-ctx.Done()
		srv.Close()
	}()
	log.Printf("dragond: local API on %s (agent-only=%t)", l.Addr(), agentOnly)
	if err := srv.Serve(l); err != nil && err != http.ErrServerClosed {
		return err
	}
	return nil
}
