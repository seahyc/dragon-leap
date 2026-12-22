package dragond

import (
	"context"
	"crypto/tls"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const Version = "0.1.0"

type Daemon struct {
	cfg     *Config
	eng     *Engine
	lc      *LocalClient
	mode    string
	coexist Coexistence

	mu      sync.Mutex
	control *ProbeResult
	derp    []RegionProbe
	dns     *ProbeResult
	pings   map[string]PeerPing
	probed  bool
	acting  sync.Mutex // serialises changes
}

func NewDaemon(c *Config, mode string, co Coexistence) *Daemon {
	return &Daemon{cfg: c, eng: NewEngine(c, mode), lc: NewLocalClient(c.engineSocket()), mode: mode, coexist: co, pings: map[string]PeerPing{}}
}

func (d *Daemon) Engine() *Engine { return d.eng }

func (d *Daemon) inputs(ctx context.Context) Inputs {
	up, eerr := d.eng.Running()
	in := Inputs{Version: Version, Mode: d.mode, Coexist: d.coexist, EngineUp: up, EngineErr: eerr, Now: time.Now()}
	if d.mode == "userspace" {
		in.Socks5 = d.cfg.Engine.Socks5
	}
	cctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	ls, err := d.lc.Status(cctx)
	if err != nil {
		in.EngineUp = false
		if in.EngineErr == "" {
			in.EngineErr = "local API: " + err.Error()
		}
		return in
	}
	in.LS = ls
	if p, err := d.lc.Prefs(cctx); err == nil {
		in.ControlURL = p.ControlURL
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	in.Control, in.DERP, in.DNS, in.Probed = d.control, d.derp, d.dns, d.probed
	in.Pings = map[string]PeerPing{}
	for k, v := range d.pings {
		in.Pings[k] = v
	}
	return in
}

// Status is instant: live engine state plus the latest probe results.
func (d *Daemon) Status(ctx context.Context) Status { return Assemble(d.inputs(ctx)) }

// Doctor runs every probe now, then assembles.
func (d *Daemon) Doctor(ctx context.Context) Status {
	d.RunProbes(ctx)
	st := d.Status(ctx)
	st.Probes = d.probeList()
	switch {
	case st.FailingLayer != nil:
	case st.Health == "working":
		st.Detail = "all layers pass: " + st.Detail
	}
	return st
}

// probeList is the doctor's per-probe evidence: [{name, ok, detail, ms}].
func (d *Daemon) probeList() []map[string]any {
	d.mu.Lock()
	defer d.mu.Unlock()
	out := []map[string]any{}
	add := func(name string, r ProbeResult) {
		out = append(out, map[string]any{"name": name, "ok": r.OK, "detail": r.Detail, "ms": r.MS})
	}
	if d.control != nil {
		add("control", *d.control)
	}
	for _, r := range d.derp {
		add("derp:"+r.Code, r.ProbeResult)
	}
	if d.dns != nil {
		add("dns", *d.dns)
	}
	keys := make([]string, 0, len(d.pings))
	for k := range d.pings {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		p := d.pings[k]
		det := p.Err
		if p.OK {
			det = fmt.Sprintf("%s in %.1f ms", map[bool]string{true: "direct", false: "via relay " + p.Relay}[p.Direct], p.LatencyMS)
		}
		add("ping:"+k[:min(len(k), 16)], ProbeResult{OK: p.OK, Detail: det})
	}
	return out
}

// Prober refreshes probes on an interval.
func (d *Daemon) Prober(ctx context.Context) {
	t := time.NewTicker(d.cfg.Interval())
	defer t.Stop()
	time.Sleep(2 * time.Second)
	for {
		d.RunProbes(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

func (d *Daemon) RunProbes(ctx context.Context) {
	sctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	ls, err := d.lc.Status(sctx)
	cancel()
	if err != nil || ls.BackendState != "Running" {
		d.mu.Lock()
		d.probed = err == nil
		d.mu.Unlock()
		return
	}
	pctx, cancel2 := context.WithTimeout(ctx, 3*time.Second)
	prefs, _ := d.lc.Prefs(pctx)
	cancel2()
	to := d.cfg.Timeout()
	var wg sync.WaitGroup
	var control *ProbeResult
	var derp []RegionProbe
	var dns *ProbeResult
	pings := map[string]PeerPing{}
	var pmu sync.Mutex
	if prefs != nil && prefs.ControlURL != "" {
		wg.Add(1)
		go func() { defer wg.Done(); r := probeControl(ctx, prefs.ControlURL, to); control = &r }()
	}
	wg.Add(1)
	go func() {
		defer wg.Done()
		mctx, c := context.WithTimeout(ctx, 3*time.Second)
		defer c()
		if m, err := d.lc.DERPMap(mctx); err == nil {
			derp = probeDERP(ctx, m, to)
		}
	}()
	if ls.CurrentTailnet != nil && ls.CurrentTailnet.MagicDNSEnabled && ls.Self != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r := d.probeDNS(ctx, strings.TrimSuffix(ls.Self.DNSName, "."), to)
			dns = &r
		}()
	}
	n := 0
	for _, p := range ls.Peer {
		if !p.Online || len(p.TailscaleIPs) == 0 || n >= d.cfg.Probes.MaxPingPeers {
			continue
		}
		n++
		wg.Add(1)
		go func(p *LPeer) {
			defer wg.Done()
			r := d.pingPeer(ctx, p.TailscaleIPs[0], to)
			pmu.Lock()
			pings[p.PublicKey] = r
			pmu.Unlock()
		}(p)
	}
	wg.Wait()
	d.mu.Lock()
	d.control, d.derp, d.dns, d.pings, d.probed = control, derp, dns, pings, true
	d.mu.Unlock()
}

func probeControl(ctx context.Context, base string, to time.Duration) ProbeResult {
	ctx, cancel := context.WithTimeout(ctx, to)
	defer cancel()
	t0 := time.Now()
	req, err := http.NewRequestWithContext(ctx, "GET", strings.TrimRight(base, "/")+"/key?v=999", nil)
	if err != nil {
		return ProbeResult{Detail: err.Error()}
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return ProbeResult{Detail: "cannot reach the control plane at " + base + ": " + shortErr(err)}
	}
	resp.Body.Close()
	ms := time.Since(t0).Milliseconds()
	if resp.StatusCode >= 500 {
		return ProbeResult{Detail: fmt.Sprintf("control plane answered %d", resp.StatusCode), MS: ms}
	}
	return ProbeResult{OK: true, Detail: fmt.Sprintf("control plane reachable (%d ms)", ms), MS: ms}
}

func probeDERP(ctx context.Context, m *LDERPMap, to time.Duration) []RegionProbe {
	var out []RegionProbe
	var mu sync.Mutex
	var wg sync.WaitGroup
	for _, r := range m.Regions {
		for _, n := range r.Nodes {
			if n.STUNOnly {
				continue
			}
			wg.Add(1)
			go func(code string, id int, host string, port int, insecure bool) {
				defer wg.Done()
				res := probeDERPNode(ctx, host, port, insecure, to)
				mu.Lock()
				out = append(out, RegionProbe{ID: id, Code: code, ProbeResult: res})
				mu.Unlock()
			}(r.RegionCode, r.RegionID, n.HostName, n.DERPPort, n.InsecureForTests)
			break // one node per region is enough to judge the region
		}
	}
	wg.Wait()
	sortRegions(out)
	return out
}

func sortRegions(r []RegionProbe) {
	for i := 1; i < len(r); i++ {
		for j := i; j > 0 && r[j].ID < r[j-1].ID; j-- {
			r[j], r[j-1] = r[j-1], r[j]
		}
	}
}

func probeDERPNode(ctx context.Context, host string, port int, insecure bool, to time.Duration) ProbeResult {
	if port == 0 {
		port = 443
	}
	scheme := "https"
	if insecure || port == 80 {
		scheme = "http"
	}
	ctx, cancel := context.WithTimeout(ctx, to)
	defer cancel()
	t0 := time.Now()
	tr := &http.Transport{TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12}, DisableKeepAlives: true}
	defer tr.CloseIdleConnections()
	req, _ := http.NewRequestWithContext(ctx, "GET", scheme+"://"+net.JoinHostPort(host, strconv.Itoa(port))+"/derp/probe", nil)
	resp, err := (&http.Client{Transport: tr}).Do(req)
	if err != nil {
		return ProbeResult{Detail: shortErr(err)}
	}
	resp.Body.Close()
	ms := time.Since(t0).Milliseconds()
	if resp.StatusCode != 200 {
		return ProbeResult{Detail: fmt.Sprintf("relay answered %d", resp.StatusCode), MS: ms}
	}
	return ProbeResult{OK: true, MS: ms, Detail: fmt.Sprintf("%d ms", ms)}
}

func (d *Daemon) probeDNS(ctx context.Context, name string, to time.Duration) ProbeResult {
	ctx, cancel := context.WithTimeout(ctx, to)
	defer cancel()
	t0 := time.Now()
	ok, err := d.lc.DNSResolves(ctx, name)
	ms := time.Since(t0).Milliseconds()
	switch {
	case err != nil:
		return ProbeResult{Detail: "MagicDNS query failed: " + shortErr(err), MS: ms}
	case !ok:
		return ProbeResult{Detail: "MagicDNS does not resolve " + name, MS: ms}
	}
	return ProbeResult{OK: true, MS: ms, Detail: fmt.Sprintf("%s resolves (%d ms)", name, ms)}
}

// pingPeer disco-pings a peer up to three times: the first packet often goes via the relay
// while a direct path is being negotiated, so a later ping may report direct.
func (d *Daemon) pingPeer(ctx context.Context, ip string, to time.Duration) PeerPing {
	var best PeerPing
	best.At = time.Now()
	for i := 0; i < 3; i++ {
		pctx, cancel := context.WithTimeout(ctx, to)
		r, err := d.lc.Ping(pctx, ip)
		cancel()
		switch {
		case err != nil:
			best.Err = shortErr(err)
		case r.Err != "":
			best.Err = r.Err
		default:
			cur := PeerPing{OK: true, LatencyMS: r.LatencySeconds * 1000, Direct: r.Endpoint != "", Endpoint: r.Endpoint, Relay: r.DERPRegionCode, At: time.Now()}
			if !best.OK || (cur.Direct && !best.Direct) {
				best = cur
			}
			if best.Direct {
				return best
			}
		}
		if i < 2 {
			select {
			case <-ctx.Done():
				return best
			case <-time.After(500 * time.Millisecond):
			}
		}
	}
	return best
}

func shortErr(err error) string {
	s := err.Error()
	if len(s) > 200 {
		s = s[:200]
	}
	return s
}

// ---- actions ----

type UpRequest struct {
	ControlURL        string   `json:"control_url"`
	AuthKey           string   `json:"auth_key"`
	Hostname          string   `json:"hostname"`
	AcceptDNS         *bool    `json:"accept_dns"`
	AdvertiseRoutes   []string `json:"advertise_routes"`
	AdvertiseExitNode bool     `json:"advertise_exit_node"`
}

type ActionError struct {
	Status int
	Msg    string
}

func (e *ActionError) Error() string { return e.Msg }

func bad(f string, a ...any) error { return &ActionError{400, fmt.Sprintf(f, a...)} }

func (d *Daemon) Up(ctx context.Context, r UpRequest) (Status, error) {
	d.acting.Lock()
	defer d.acting.Unlock()
	if up, _ := d.eng.Running(); !up {
		return Status{}, &ActionError{503, "the engine is not running yet; try again in a moment"}
	}
	ls, err := d.lc.Status(ctx)
	if err != nil {
		return Status{}, &ActionError{503, "engine not ready: " + shortErr(err)}
	}
	args := []string{"up", "--reset", "--timeout=40s"}
	// Always name the control server: `up --reset` would otherwise fall back to the engine's
	// built-in default, which is Tailscale's public control plane.
	control := r.ControlURL
	if control == "" {
		if p, _ := d.lc.Prefs(ctx); p != nil {
			control = p.ControlURL
		}
	}
	if err := checkControlURL(control); err != nil {
		return Status{}, err
	}
	args = append(args, "--login-server="+control)
	if r.Hostname != "" {
		args = append(args, "--hostname="+r.Hostname)
	}
	acceptDNS := true
	if r.AcceptDNS != nil {
		acceptDNS = *r.AcceptDNS
	}
	args = append(args, "--accept-dns="+strconv.FormatBool(acceptDNS))
	if len(r.AdvertiseRoutes) > 0 {
		args = append(args, "--advertise-routes="+strings.Join(r.AdvertiseRoutes, ","))
	}
	if r.AdvertiseExitNode {
		args = append(args, "--advertise-exit-node")
	}
	if r.AuthKey != "" {
		if len(r.AuthKey) > 512 || strings.ContainsAny(r.AuthKey, " \n\t") {
			return Status{}, bad("auth_key is malformed")
		}
		// The key goes in a 0600 file in our private directory, never on argv.
		f, err := os.CreateTemp(d.cfg.engineDir(), ".authkey-")
		if err != nil {
			return Status{}, err
		}
		defer os.Remove(f.Name())
		f.Chmod(0o600)
		f.WriteString(r.AuthKey)
		f.Close()
		args = append(args, "--auth-key=file:"+f.Name())
	} else if ls.BackendState == "NeedsLogin" || ls.BackendState == "NoState" {
		return Status{}, bad("this device is not logged in: an auth_key from `dragonctl pair` is required")
	}
	if out, err := d.eng.CLI(ctx, args...); err != nil {
		return Status{}, &ActionError{502, "engine refused: " + redactKey(out, r.AuthKey)}
	}
	d.RunProbes(ctx)
	return d.Status(ctx), nil
}

func checkControlURL(raw string) error {
	if raw == "" {
		return bad("control_url is required the first time")
	}
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return bad("control_url %q is not a URL", raw)
	}
	if strings.Contains(u.Hostname(), "tailscale.com") {
		return bad("control_url points at Tailscale's own control plane; DragonLeap uses your own")
	}
	if u.Scheme != "https" {
		if ip := net.ParseIP(u.Hostname()); u.Scheme == "http" && (u.Hostname() == "localhost" || (ip != nil && ip.IsLoopback())) {
			return nil
		}
		return bad("control_url must be https (an auth key would cross the network in clear text)")
	}
	return nil
}

func redactKey(s, key string) string {
	if key != "" {
		s = strings.ReplaceAll(s, key, "[key]")
	}
	return s
}

func (d *Daemon) simple(ctx context.Context, args ...string) (Status, error) {
	d.acting.Lock()
	defer d.acting.Unlock()
	if out, err := d.eng.CLI(ctx, args...); err != nil {
		return Status{}, &ActionError{502, "engine refused: " + out}
	}
	return d.Status(ctx), nil
}

func (d *Daemon) Down(ctx context.Context) (Status, error)   { return d.simple(ctx, "down") }
func (d *Daemon) Logout(ctx context.Context) (Status, error) { return d.simple(ctx, "logout") }

// ResolvePeer maps a name, MagicDNS name or address to the peer's first address.
func ResolvePeer(ls *LStatus, name string) (*LPeer, error) {
	n := strings.TrimSuffix(strings.ToLower(name), ".")
	for _, p := range ls.Peer {
		dns := strings.TrimSuffix(strings.ToLower(p.DNSName), ".")
		if strings.ToLower(p.HostName) == n || dns == n || strings.HasPrefix(dns, n+".") {
			return p, nil
		}
		for _, ip := range p.TailscaleIPs {
			if ip == name {
				return p, nil
			}
		}
	}
	return nil, bad("no peer named %q", name)
}

func (d *Daemon) Exit(ctx context.Context, peer string) (Status, error) {
	if peer == "" || peer == "none" {
		return d.simple(ctx, "set", "--exit-node=")
	}
	ls, err := d.lc.Status(ctx)
	if err != nil {
		return Status{}, err
	}
	p, err := ResolvePeer(ls, peer)
	if err != nil {
		return Status{}, err
	}
	if !p.ExitNodeOption {
		return Status{}, bad("%s does not offer to be an exit node", p.HostName)
	}
	return d.simple(ctx, "set", "--exit-node="+p.TailscaleIPs[0])
}

func (d *Daemon) AdvertiseRoutes(ctx context.Context, add string) (Status, error) {
	p, err := d.lc.Prefs(ctx)
	if err != nil {
		return Status{}, err
	}
	routes := append([]string{}, p.AdvertiseRoutes...)
	for _, r := range routes {
		if r == add {
			return d.Status(ctx), nil
		}
	}
	return d.simple(ctx, "set", "--advertise-routes="+strings.Join(append(routes, add), ","))
}

type PingResult struct {
	OK        bool    `json:"ok"`
	Path      string  `json:"path"`
	LatencyMS float64 `json:"latency_ms"`
	Endpoint  string  `json:"endpoint"`
	Relay     string  `json:"relay"`
	Error     string  `json:"error,omitempty"`
}

func (d *Daemon) Ping(ctx context.Context, peer string) (PingResult, error) {
	ls, err := d.lc.Status(ctx)
	if err != nil {
		return PingResult{}, err
	}
	p, err := ResolvePeer(ls, peer)
	if err != nil {
		return PingResult{}, err
	}
	if len(p.TailscaleIPs) == 0 {
		return PingResult{}, bad("peer has no address")
	}
	r := d.pingPeer(ctx, p.TailscaleIPs[0], d.cfg.Timeout())
	out := PingResult{OK: r.OK, LatencyMS: r.LatencyMS, Endpoint: r.Endpoint, Relay: r.Relay, Error: r.Err, Path: "none"}
	if r.OK {
		out.Path = map[bool]string{true: "direct", false: "derp"}[r.Direct]
	}
	return out, nil
}
