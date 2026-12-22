package dragond

import (
	"fmt"
	"sort"
	"strings"
	"time"
)

// The status contract (docs/tailnet/04-phase1-interfaces.md). Assemble is a pure function of
// probe results so every failure mode can be unit tested.

var layerOrder = []string{"engine", "auth", "control", "derp", "dns", "path"}

type Layer struct {
	Name    string `json:"name"`
	OK      bool   `json:"ok"`
	Skipped bool   `json:"skipped"`
	Detail  string `json:"detail"`
	MS      *int64 `json:"ms"`
}

type PeerStatus struct {
	Name          string     `json:"name"`
	DNSName       string     `json:"dns_name"`
	IPs           []string   `json:"ips"`
	Online        bool       `json:"online"`
	Path          string     `json:"path"` // direct | derp | none
	Endpoint      string     `json:"endpoint"`
	Relay         string     `json:"relay"`
	LatencyMS     *float64   `json:"latency_ms"`
	LastHandshake *time.Time `json:"last_handshake"`
	OS            string     `json:"os"`
	ExitNode      bool       `json:"exit_node"`
}

type PathSummary struct {
	Summary  string `json:"summary"` // direct | derp | mixed | none | no_peers
	Direct   int    `json:"direct"`
	DERP     int    `json:"derp"`
	None     int    `json:"none"`
	HomeDERP string `json:"home_derp"`
}

type SelfInfo struct {
	Hostname   string     `json:"hostname"`
	DNSName    string     `json:"dns_name"`
	IPs        []string   `json:"ips"`
	ControlURL string     `json:"control_url"`
	KeyExpiry  *time.Time `json:"key_expiry"`
}

type EngineInfo struct {
	Name         string `json:"name"`
	Version      string `json:"version"`
	Mode         string `json:"mode"`
	Running      bool   `json:"running"`
	BackendState string `json:"backend_state"`
	Socks5       string `json:"socks5,omitempty"`
}

type Status struct {
	Schema       int          `json:"schema"`
	Product      string       `json:"product"`
	Version      string       `json:"version"`
	Engine       EngineInfo   `json:"engine"`
	State        string       `json:"state"`
	Health       string       `json:"health"`
	Detail       string       `json:"detail"`
	FailingLayer *string      `json:"failing_layer"`
	SuggestedFix *string      `json:"suggested_fix"`
	Self         SelfInfo     `json:"self"`
	Layers       []Layer      `json:"layers"`
	Path         PathSummary  `json:"path"`
	Peers        []PeerStatus `json:"peers"`
	Coexistence  Coexistence  `json:"coexistence"`
	CheckedAt    string       `json:"checked_at"`
	Probes       any          `json:"probes,omitempty"`
}

// ProbeResult is one active probe's outcome.
type ProbeResult struct {
	OK     bool
	Detail string
	MS     int64
}

type RegionProbe struct {
	ID   int
	Code string
	ProbeResult
}

type PeerPing struct {
	OK        bool
	LatencyMS float64
	Direct    bool
	Endpoint  string
	Relay     string
	Err       string
	At        time.Time
}

// Inputs to Assemble.
type Inputs struct {
	Version    string
	Mode       string
	Coexist    Coexistence
	Socks5     string
	EngineUp   bool
	EngineErr  string
	LS         *LStatus
	ControlURL string
	Control    *ProbeResult  // nil: not probed yet
	DERP       []RegionProbe // nil: not probed yet
	DNS        *ProbeResult
	Pings      map[string]PeerPing // by peer node key or first IP
	Probed     bool                // at least one probe cycle finished
	Now        time.Time
}

func ptr[T any](v T) *T { return &v }

func Assemble(in Inputs) Status {
	st := Status{Schema: 1, Product: "dragond", Version: in.Version, CheckedAt: in.Now.UTC().Format(time.RFC3339),
		Coexistence: in.Coexist, Peers: []PeerStatus{}, Layers: []Layer{},
		Engine: EngineInfo{Name: "tailscaled", Mode: in.Mode, Running: in.EngineUp, Socks5: in.Socks5}}
	st.Self.ControlURL = in.ControlURL
	set := func(l Layer) { st.Layers = append(st.Layers, l) }
	skip := func(name, why string) { set(Layer{Name: name, OK: true, Skipped: true, Detail: why}) }
	fail := func(layer, state, health, detail, fix string) Status {
		st.State, st.Health, st.Detail = state, health, detail
		st.FailingLayer, st.SuggestedFix = &layer, &fix
		return st
	}
	skipRest := func(from string, why string) {
		seen := false
		for _, n := range layerOrder {
			if n == from {
				seen = true
			}
			if seen && !have(st.Layers, n) {
				skip(n, why)
			}
		}
	}

	// engine
	if !in.EngineUp || in.LS == nil {
		msg := "the Tailscale engine is not answering"
		if in.EngineErr != "" {
			msg += ": " + in.EngineErr
		}
		set(Layer{Name: "engine", Detail: msg})
		skipRest("auth", "engine is down")
		out := fail("engine", "error", "down", msg, "check `journalctl -u dragond` and that the engine binary is installed; dragond restarts it automatically")
		return out
	}
	ls := in.LS
	st.Engine.Version, st.Engine.BackendState = trimVer(ls.Version), ls.BackendState
	set(Layer{Name: "engine", OK: true, Detail: "engine " + trimVer(ls.Version) + " running (" + in.Mode + " mode)"})
	if ls.Self != nil {
		st.Self.Hostname, st.Self.DNSName, st.Self.IPs, st.Self.KeyExpiry = ls.Self.HostName, strings.TrimSuffix(ls.Self.DNSName, "."), ls.Self.TailscaleIPs, ls.Self.KeyExpiry
		st.Path.HomeDERP = ls.Self.Relay
	}
	if st.Self.IPs == nil {
		st.Self.IPs = []string{}
	}

	// auth
	switch ls.BackendState {
	case "Running":
		d := "logged in"
		if e := st.Self.KeyExpiry; e != nil && e.Sub(in.Now) < 7*24*time.Hour && e.After(in.Now) {
			d += fmt.Sprintf("; node key expires %s", e.Format("2006-01-02"))
		}
		set(Layer{Name: "auth", OK: true, Detail: d})
	case "Stopped":
		set(Layer{Name: "auth", OK: true, Detail: "stopped by `dragonctl down`"})
		skipRest("control", "stopped")
		st.State, st.Health, st.Detail = "stopped", "off", "DragonLeap tailnet is stopped (dragonctl up to start)"
		return st
	case "NeedsLogin", "NoState":
		set(Layer{Name: "auth", Detail: "this device is not logged in (or its key was revoked or expired)"})
		skipRest("control", "not logged in")
		st.Engine.Running = true
		return fail("auth", "needs_login", "trouble", "this device is not logged in to the tailnet", "pair it: `dragonctl pair` on a machine with plane access, then `dragonctl up --server URL --key-file FILE`")
	case "NeedsMachineAuth":
		set(Layer{Name: "auth", Detail: "waiting for an admin to approve this device"})
		skipRest("control", "not approved")
		return fail("auth", "needs_login", "trouble", "this device is waiting for approval", "approve it on the control plane, or pair with a pre-auth key")
	default:
		set(Layer{Name: "auth", Detail: "engine state " + ls.BackendState})
		skipRest("control", "engine not running")
		st.State, st.Health, st.Detail = "starting", "unknown", "the engine is "+strings.ToLower(ls.BackendState)
		return st
	}

	// control
	switch {
	case in.Control == nil:
		skip("control", "not probed yet")
	case in.Control.OK:
		set(Layer{Name: "control", OK: true, Detail: in.Control.Detail, MS: &in.Control.MS})
	default:
		set(Layer{Name: "control", Detail: in.Control.Detail})
	}
	// derp
	set(derpLayer(in, ls))
	// dns
	magic := ls.CurrentTailnet != nil && ls.CurrentTailnet.MagicDNSEnabled
	switch {
	case !magic:
		skip("dns", "MagicDNS is off")
	case in.DNS == nil:
		skip("dns", "not probed yet")
	case in.DNS.OK:
		set(Layer{Name: "dns", OK: true, Detail: in.DNS.Detail, MS: &in.DNS.MS})
	default:
		set(Layer{Name: "dns", Detail: in.DNS.Detail})
	}

	// peers and path
	var names []string
	byName := map[string]*LPeer{}
	for _, p := range ls.Peer {
		names = append(names, p.HostName+"\x00"+p.ID)
		byName[p.HostName+"\x00"+p.ID] = p
	}
	sort.Strings(names)
	for _, k := range names {
		p := byName[k]
		ps := PeerStatus{Name: p.HostName, DNSName: strings.TrimSuffix(p.DNSName, "."), IPs: p.TailscaleIPs, Online: p.Online,
			Endpoint: p.CurAddr, Relay: p.Relay, OS: p.OS, ExitNode: p.ExitNode, LastHandshake: realTime(p.LastHandshake)}
		if ps.IPs == nil {
			ps.IPs = []string{}
		}
		switch {
		case !p.Online:
			ps.Path = "none"
		case p.CurAddr != "":
			ps.Path = "direct"
		case p.Relay != "":
			ps.Path = "derp"
		default:
			ps.Path = "none"
		}
		if pr, ok := in.Pings[p.PublicKey]; ok && p.Online && in.Now.Sub(pr.At) < 3*time.Minute {
			if pr.OK {
				ps.Path = map[bool]string{true: "direct", false: "derp"}[pr.Direct]
				ps.LatencyMS = &pr.LatencyMS
				if pr.Endpoint != "" {
					ps.Endpoint = pr.Endpoint
				}
			} else {
				ps.Path = "none"
			}
		}
		st.Peers = append(st.Peers, ps)
		if !p.Online {
			continue
		}
		switch ps.Path {
		case "direct":
			st.Path.Direct++
		case "derp":
			st.Path.DERP++
		default:
			st.Path.None++
		}
	}
	online := st.Path.Direct + st.Path.DERP + st.Path.None
	switch {
	case online == 0:
		st.Path.Summary = "no_peers"
		skip("path", "no other device is online")
	case st.Path.None > 0:
		st.Path.Summary = "none"
		if st.Path.Direct+st.Path.DERP > 0 {
			st.Path.Summary = "mixed"
		}
		set(Layer{Name: "path", Detail: fmt.Sprintf("%d of %d online peers unreachable", st.Path.None, online)})
	default:
		st.Path.Summary = map[bool]string{true: "mixed", false: "derp"}[st.Path.Direct > 0 && st.Path.DERP > 0]
		if st.Path.DERP == 0 {
			st.Path.Summary = "direct"
		}
		set(Layer{Name: "path", OK: true, Detail: fmt.Sprintf("%d direct, %d via relay", st.Path.Direct, st.Path.DERP)})
	}

	// verdict
	for _, l := range st.Layers {
		if !l.OK && !l.Skipped {
			st.FailingLayer = ptr(l.Name)
			break
		}
	}
	switch {
	case st.FailingLayer != nil:
		l := *st.FailingLayer
		st.State, st.Health = "degraded", "trouble"
		st.Detail, st.SuggestedFix = layerDetail(st.Layers, l), ptr(layerFix(l, in))
	case !in.Probed:
		st.State, st.Health, st.Detail = "connected", "unknown", "connected; probes have not finished yet"
	default:
		st.State, st.Health = "connected", "working"
		st.Detail = fmt.Sprintf("connected as %s; %s", st.Self.DNSName, pathPhrase(st.Path))
	}
	return st
}

func derpLayer(in Inputs, ls *LStatus) Layer {
	home := ""
	if ls.Self != nil {
		home = ls.Self.Relay
	}
	if in.DERP == nil {
		return Layer{Name: "derp", OK: true, Skipped: true, Detail: "not probed yet"}
	}
	if len(in.DERP) == 0 {
		return Layer{Name: "derp", Detail: "the control plane's relay map has no regions"}
	}
	var okN int
	var parts []string
	var homeRes *RegionProbe
	for i, r := range in.DERP {
		if r.OK {
			okN++
		}
		parts = append(parts, fmt.Sprintf("%s %s", r.Code, map[bool]string{true: fmt.Sprintf("%d ms", r.MS), false: "unreachable"}[r.OK]))
		if r.Code == home && home != "" {
			homeRes = &in.DERP[i]
		}
	}
	d := strings.Join(parts, ", ")
	switch {
	case okN == 0:
		return Layer{Name: "derp", Detail: "no relay reachable: " + d}
	case homeRes != nil && !homeRes.OK:
		return Layer{Name: "derp", Detail: "home relay " + home + " unreachable (" + d + ")"}
	}
	l := Layer{Name: "derp", OK: true, Detail: d}
	if homeRes != nil {
		l.MS = &homeRes.MS
	}
	return l
}

func layerDetail(ls []Layer, name string) string {
	for _, l := range ls {
		if l.Name == name {
			return name + ": " + l.Detail
		}
	}
	return name
}

func layerFix(layer string, in Inputs) string {
	switch layer {
	case "control":
		return "check that " + in.ControlURL + " is reachable from this network (DNS, firewall, TLS certificate) and that the control plane is running"
	case "derp":
		return "relays use HTTPS (TCP 443) plus STUN (UDP 3478); check that a firewall is not blocking the relay host"
	case "dns":
		return "MagicDNS does not resolve: check the control plane's DNS settings and `dragonctl doctor`"
	case "path":
		return "a peer is online but no direct or relayed path works: check the peer's own `dragonctl status`, and relay reachability on both sides"
	}
	return "run `dragonctl doctor`"
}

func pathPhrase(p PathSummary) string {
	switch p.Summary {
	case "no_peers":
		return "no other device is online"
	case "direct":
		return fmt.Sprintf("%d peer(s) direct", p.Direct)
	case "derp":
		return fmt.Sprintf("%d peer(s) via relay %s", p.DERP, p.HomeDERP)
	}
	return fmt.Sprintf("%d direct, %d via relay", p.Direct, p.DERP)
}

func have(ls []Layer, n string) bool {
	for _, l := range ls {
		if l.Name == n {
			return true
		}
	}
	return false
}

func trimVer(v string) string {
	if i := strings.Index(v, "-"); i > 0 {
		return v[:i]
	}
	return v
}

func realTime(t time.Time) *time.Time {
	if t.IsZero() || t.Year() < 2000 {
		return nil
	}
	return &t
}
