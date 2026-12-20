// Package dragond implements the DragonLeap device daemon: it supervises a pinned Tailscale
// engine, probes every layer between this device and its peers, and serves a stable local
// API. The engine is an implementation detail behind that API.
package dragond

import (
	"fmt"
	"regexp"
	"runtime"
	"strings"
	"time"

	"github.com/BurntSushi/toml"
	"github.com/seahyc/dragon-leap/tailnet/internal/fsutil"
)

type Config struct {
	StateDir string       `toml:"state_dir"`
	Engine   EngineConfig `toml:"engine"`
	API      APIConfig    `toml:"api"`
	Probes   ProbeConfig  `toml:"probes"`
}

type EngineConfig struct {
	Binary  string `toml:"binary"` // pinned tailscaled
	CLI     string `toml:"cli"`    // pinned tailscale CLI from the same release
	SHA256  string `toml:"sha256"` // optional pin for Binary
	Mode    string `toml:"mode"`   // auto | tun | userspace
	TunName string `toml:"tun_name"`
	UDPPort int    `toml:"udp_port"`
	Socks5  string `toml:"socks5"` // userspace mode: local SOCKS5 proxy into the tailnet
}

type APIConfig struct {
	Socket      string `toml:"socket"`
	Group       string `toml:"group"`
	AgentSocket string `toml:"agent_socket"` // optional: read-and-propose only, safe to give an agent
}

type ProbeConfig struct {
	Interval     string `toml:"interval"`
	Timeout      string `toml:"timeout"`
	MaxPingPeers int    `toml:"max_ping_peers"`
}

// DefaultTunName is the tunnel device the engine creates. macOS only has numbered utun
// devices, so "utun" lets the kernel pick the next free one; Linux gets a stable named device.
func DefaultTunName(goos string) string {
	if goos == "darwin" {
		return "utun"
	}
	return "dragon0"
}

var tunNameRE = map[string]*regexp.Regexp{
	"darwin": regexp.MustCompile(`^utun[0-9]*$`),
	"linux":  regexp.MustCompile(`^[A-Za-z][A-Za-z0-9_.-]{0,14}$`),
}

func DefaultConfig() Config {
	return Config{
		StateDir: "/var/lib/dragonleap/dragond",
		Engine: EngineConfig{
			Binary: "/usr/local/lib/dragonleap/dragond-engine", CLI: "/usr/local/lib/dragonleap/dragond-engine-cli",
			Mode: "auto", TunName: DefaultTunName(runtime.GOOS),
			// Not the stock Tailscale port, so a host that also runs Tailscale does not clash.
			UDPPort: 41642, Socks5: "127.0.0.1:1056",
		},
		API:    APIConfig{Socket: "/run/dragonleap/dragond.sock"},
		Probes: ProbeConfig{Interval: "20s", Timeout: "5s", MaxPingPeers: 8},
	}
}

func LoadConfig(path string) (Config, error) {
	cfg := DefaultConfig()
	md, err := toml.DecodeFile(path, &cfg)
	if err != nil {
		return cfg, fmt.Errorf("%s: %w", path, err)
	}
	if u := md.Undecoded(); len(u) > 0 {
		ks := make([]string, len(u))
		for i, k := range u {
			ks[i] = k.String()
		}
		return cfg, fmt.Errorf("%s: unknown keys: %s", path, strings.Join(ks, ", "))
	}
	return cfg, cfg.Validate()
}

func (c *Config) Validate() error {
	var errs []string
	add := func(f string, a ...any) { errs = append(errs, fmt.Sprintf(f, a...)) }
	switch c.Engine.Mode {
	case "auto", "tun", "userspace":
	default:
		add("engine.mode must be auto, tun or userspace")
	}
	if re := tunNameRE[runtime.GOOS]; re != nil && !re.MatchString(c.Engine.TunName) {
		add("engine.tun_name %q is not valid on %s", c.Engine.TunName, runtime.GOOS)
	}
	if c.Engine.UDPPort < 0 || c.Engine.UDPPort > 65535 {
		add("engine.udp_port out of range")
	}
	if c.StateDir == "" || c.API.Socket == "" {
		add("state_dir and api.socket are required")
	}
	if len(c.engineSocket()) > 100 || len(c.API.Socket) > 100 || len(c.API.AgentSocket) > 100 {
		add("socket path too long (unix sockets allow 108 bytes)")
	}
	if d, err := fsutil.ParseDuration(c.Probes.Interval); err != nil || d < time.Second {
		add("probes.interval must be a duration of at least 1s")
	}
	if d, err := fsutil.ParseDuration(c.Probes.Timeout); err != nil || d < 500*time.Millisecond {
		add("probes.timeout must be a duration of at least 500ms")
	}
	if len(errs) > 0 {
		return fmt.Errorf("invalid config:\n  - %s", strings.Join(errs, "\n  - "))
	}
	return nil
}

func (c *Config) engineDir() string    { return c.StateDir + "/engine" }
func (c *Config) engineSocket() string { return c.engineDir() + "/ts.sock" }
func (c *Config) Interval() time.Duration {
	d, _ := fsutil.ParseDuration(c.Probes.Interval)
	return d
}
func (c *Config) Timeout() time.Duration { d, _ := fsutil.ParseDuration(c.Probes.Timeout); return d }
