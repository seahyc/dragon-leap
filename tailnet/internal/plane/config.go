// Package plane implements dragonplane: the DragonLeap control plane. It supervises a pinned
// Headscale as the Tailscale-compatible core and owns the product API in front of it.
package plane

import (
	"fmt"
	"net"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"

	"github.com/BurntSushi/toml"
	"github.com/seahyc/dragon-leap/tailnet/internal/fsutil"
)

type Config struct {
	StateDir  string          `toml:"state_dir"`
	Server    ServerConfig    `toml:"server"`
	Headscale HeadscaleConfig `toml:"headscale"`
	Network   NetworkConfig   `toml:"network"`
	DERP      DERPConfig      `toml:"derp"`
	Pairing   PairingConfig   `toml:"pairing"`
	ACL       ACLConfig       `toml:"acl"`
}

type ServerConfig struct {
	PublicURL         string `toml:"public_url"`    // what clients put in --login-server
	Listen            string `toml:"listen"`        // the edge: product API and proxied control paths
	TLSCertFile       string `toml:"tls_cert_file"` // empty: plain HTTP, only on loopback or behind a TLS proxy
	TLSKeyFile        string `toml:"tls_key_file"`
	AllowInsecureHTTP bool   `toml:"allow_insecure_http"` // allow plain HTTP on a non-loopback address
}

type HeadscaleConfig struct {
	Binary string `toml:"binary"`      // pinned headscale executable
	SHA256 string `toml:"sha256"`      // verified before every start
	Listen string `toml:"listen"`      // loopback only
	GRPC   string `toml:"grpc_listen"` // loopback only; headscale's own gRPC
}

type NetworkConfig struct {
	BaseDomain  string   `toml:"base_domain"`
	IPv4Prefix  string   `toml:"ipv4_prefix"`
	IPv6Prefix  string   `toml:"ipv6_prefix"`
	MagicDNS    bool     `toml:"magic_dns"`
	Nameservers []string `toml:"nameservers"`
}

type DERPConfig struct {
	RegionID    int           `toml:"region_id"`
	RegionCode  string        `toml:"region_code"`
	RegionName  string        `toml:"region_name"`
	StunListen  string        `toml:"stun_listen"`
	PublicIPv4  string        `toml:"public_ipv4"`
	PublicIPv6  string        `toml:"public_ipv6"`
	ExtraRegion []ExtraRegion `toml:"extra_region"`
}

type ExtraRegion struct {
	ID       int    `toml:"id"`
	Code     string `toml:"code"`
	Name     string `toml:"name"`
	Hostname string `toml:"hostname"`
	IPv4     string `toml:"ipv4"`
	IPv6     string `toml:"ipv6"`
	DERPPort int    `toml:"derp_port"`
	STUNPort int    `toml:"stun_port"`
}

type PairingConfig struct {
	DefaultTTL string `toml:"default_ttl"`
	MaxTTL     string `toml:"max_ttl"`
}

type ACLConfig struct {
	SameAccountAllow bool `toml:"same_account_allow"`
}

func DefaultConfig() Config {
	return Config{
		StateDir: "/var/lib/dragonleap/plane",
		Server:   ServerConfig{Listen: "127.0.0.1:8443"},
		Headscale: HeadscaleConfig{
			Binary: "/usr/local/lib/dragonleap/headscale",
			Listen: "127.0.0.1:8080",
			GRPC:   "127.0.0.1:50443",
		},
		// Inside the carrier-grade NAT range because Tailscale engines only treat addresses
		// there as tailnet addresses.
		Network: NetworkConfig{IPv4Prefix: "100.64.0.0/10", MagicDNS: true},
		DERP:    DERPConfig{RegionID: 900, RegionCode: "dl", RegionName: "DragonLeap", StunListen: "0.0.0.0:3478"},
		Pairing: PairingConfig{DefaultTTL: "10m", MaxTTL: "1h"},
		ACL:     ACLConfig{SameAccountAllow: true},
	}
}

// LoadConfig reads path, refusing unknown keys, then validates.
func LoadConfig(path string) (Config, error) {
	cfg := DefaultConfig()
	md, err := toml.DecodeFile(path, &cfg)
	if err != nil {
		return cfg, fmt.Errorf("%s: %w", path, err)
	}
	if u := md.Undecoded(); len(u) > 0 {
		keys := make([]string, len(u))
		for i, k := range u {
			keys[i] = k.String()
		}
		return cfg, fmt.Errorf("%s: unknown keys: %s", path, strings.Join(keys, ", "))
	}
	return cfg, cfg.Validate()
}

var hostRe = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$`)

func isLoopback(addr string) bool {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return false
	}
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

func (c *Config) Validate() error {
	var errs []string
	add := func(f string, a ...any) { errs = append(errs, fmt.Sprintf(f, a...)) }
	u, err := url.Parse(c.Server.PublicURL)
	switch {
	case c.Server.PublicURL == "":
		add("server.public_url is required (for example https://plane.example.com)")
	case err != nil || u.Host == "" || (u.Scheme != "https" && u.Scheme != "http"):
		add("server.public_url %q is not a valid http(s) URL", c.Server.PublicURL)
	case u.Scheme == "http" && !c.Server.AllowInsecureHTTP:
		add("server.public_url is plain http; set server.allow_insecure_http only for tests")
	case u.Path != "" && u.Path != "/":
		add("server.public_url must not have a path")
	}
	if _, _, err := net.SplitHostPort(c.Server.Listen); err != nil {
		add("server.listen %q: %v", c.Server.Listen, err)
	}
	if (c.Server.TLSCertFile == "") != (c.Server.TLSKeyFile == "") {
		add("server.tls_cert_file and server.tls_key_file go together")
	}
	if c.Server.TLSCertFile == "" && !isLoopback(c.Server.Listen) && !c.Server.AllowInsecureHTTP {
		add("server.listen %s is not loopback and no TLS files are set: configure tls_cert_file/tls_key_file, or put a TLS proxy in front and listen on loopback", c.Server.Listen)
	}
	if !isLoopback(c.Headscale.Listen) {
		add("headscale.listen %q must be a loopback address: headscale's own API must never be reachable", c.Headscale.Listen)
	}
	if !isLoopback(c.Headscale.GRPC) {
		add("headscale.grpc_listen %q must be a loopback address", c.Headscale.GRPC)
	}
	if c.Headscale.SHA256 != "" && !regexp.MustCompile(`^[0-9a-f]{64}$`).MatchString(c.Headscale.SHA256) {
		add("headscale.sha256 must be 64 lowercase hex characters")
	}
	if c.Network.BaseDomain == "" || !hostRe.MatchString(c.Network.BaseDomain) {
		add("network.base_domain is required (the MagicDNS suffix, for example tailnet.example.com)")
	}
	if h, b := strings.ToLower(c.PublicHost()), strings.ToLower(c.Network.BaseDomain); h != "" && b != "" && (h == b || strings.HasSuffix(h, "."+b)) {
		add("server.public_url host %q must not be inside network.base_domain %q: headscale refuses it, and MagicDNS could shadow the control plane's own name", h, b)
	}
	if _, _, err := net.ParseCIDR(c.Network.IPv4Prefix); err != nil {
		add("network.ipv4_prefix: %v", err)
	}
	if c.Network.IPv6Prefix != "" {
		if _, _, err := net.ParseCIDR(c.Network.IPv6Prefix); err != nil {
			add("network.ipv6_prefix: %v", err)
		}
	}
	for _, ns := range c.Network.Nameservers {
		if net.ParseIP(ns) == nil {
			add("network.nameservers: %q is not an IP address", ns)
		}
	}
	if c.DERP.RegionID <= 0 || c.DERP.RegionID > 65535 {
		add("derp.region_id out of range")
	}
	seen := map[int]bool{c.DERP.RegionID: true}
	for _, r := range c.DERP.ExtraRegion {
		if r.ID <= 0 || seen[r.ID] {
			add("derp.extra_region id %d is invalid or duplicated", r.ID)
		}
		seen[r.ID] = true
		if r.Hostname == "" || !hostRe.MatchString(r.Hostname) {
			add("derp.extra_region %d: hostname is required", r.ID)
		}
	}
	d, err1 := fsutil.ParseDuration(c.Pairing.DefaultTTL)
	m, err2 := fsutil.ParseDuration(c.Pairing.MaxTTL)
	if err1 != nil || err2 != nil || d <= 0 || m < d {
		add("pairing: default_ttl and max_ttl must be durations with 0 < default_ttl <= max_ttl")
	}
	if c.StateDir == "" {
		add("state_dir is required")
	} else if len(c.StateDir+"/headscale/hs.sock") > 100 {
		add("state_dir is too long: the headscale unix socket path would exceed the 108-byte limit")
	}
	if len(errs) > 0 {
		return fmt.Errorf("invalid config:\n  - %s", strings.Join(errs, "\n  - "))
	}
	return nil
}

func (c *Config) DefaultTTL() time.Duration {
	d, _ := fsutil.ParseDuration(c.Pairing.DefaultTTL)
	return d
}
func (c *Config) MaxTTL() time.Duration { d, _ := fsutil.ParseDuration(c.Pairing.MaxTTL); return d }

// Redacted renders the config for `config show`. There are no secrets in the file by design
// (tokens live in the state directory), but paths to key files are kept.
func (c *Config) Redacted() string {
	var b strings.Builder
	_ = toml.NewEncoder(&b).Encode(c)
	return b.String()
}

func (c *Config) PublicHost() string {
	u, _ := url.Parse(c.Server.PublicURL)
	return u.Hostname()
}

func fileExists(p string) bool { _, err := os.Stat(p); return err == nil }
