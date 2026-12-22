package dragond

import (
	"context"
	"net"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"time"
)

// LiveForeign finds another Tailscale on the running host. ownSocket is our engine's socket,
// used to recognise our own child process.
func LiveForeign(ownSocket string) []string {
	switch runtime.GOOS {
	case "linux":
		return DetectForeign("", ownSocket)
	case "darwin":
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		ps, _ := exec.CommandContext(ctx, "/bin/ps", "-axo", "pid=,args=").Output()
		ev := ForeignFromPS(string(ps), ownSocket)
		if OwnEngineRunning(string(ps), ownSocket) {
			// Our own tunnel holds addresses inside Tailscale's blocks (the plane's ranges are carved from
			// them), so address evidence is meaningless while our engine is up: rely on the process check.
			return ev
		}
		return append(ev, ForeignFromAddrs(liveAddrs())...)
	}
	return nil
}

// HaveTunDevice says whether this host can bring up a kernel tunnel device: /dev/net/tun on
// Linux; on macOS utun devices are always available to root (whether we are root is checked
// separately).
func HaveTunDevice() bool {
	switch runtime.GOOS {
	case "linux":
		_, err := os.Stat("/dev/net/tun")
		return err == nil
	case "darwin":
		return true
	}
	return false
}

func liveAddrs() map[string][]string {
	out := map[string][]string{}
	ifs, err := net.Interfaces()
	if err != nil {
		return out
	}
	for _, i := range ifs {
		as, _ := i.Addrs()
		for _, a := range as {
			out[i.Name] = append(out[i.Name], a.String())
		}
	}
	return out
}

// ForeignFromPS reads `ps -axo pid=,args=` output (macOS) for a running Tailscale: the
// daemon. Our own engine (its command line names ownSocket) is skipped. The Tailscale app's
// network extension is deliberately not evidence: macOS keeps it loaded while the VPN is off,
// and then it owns no interface, routes or DNS. When it is connected it holds a Tailscale
// address on an interface, which ForeignFromAddrs catches.
func ForeignFromPS(ps, ownSocket string) []string {
	var ev []string
	for _, line := range strings.Split(ps, "\n") {
		line = strings.TrimSpace(line)
		pid, args, ok := strings.Cut(line, " ")
		if !ok || pid == "" {
			continue
		}
		args = strings.TrimSpace(args)
		if ownSocket != "" && strings.Contains(args, ownSocket) {
			continue
		}
		exe := args
		if i := strings.Index(exe, " --"); i >= 0 {
			exe = exe[:i]
		}
		base := exe[strings.LastIndex(exe, "/")+1:]
		switch {
		case base == "tailscaled" || strings.HasPrefix(base, "tailscaled "):
			ev = append(ev, "tailscaled process "+pid)
		}
	}
	return ev
}

// OwnEngineRunning says whether ps output shows our engine (its command line names ownSocket).
func OwnEngineRunning(ps, ownSocket string) bool {
	if ownSocket == "" {
		return false
	}
	for _, line := range strings.Split(ps, "\n") {
		if strings.Contains(line, "--socket="+ownSocket) {
			return true
		}
	}
	return false
}

// ForeignFromAddrs flags an interface that holds an address from Tailscale's ranges (the
// carrier-grade NAT block or its IPv6 unique-local block).
func ForeignFromAddrs(addrs map[string][]string) []string {
	_, cgnat, _ := net.ParseCIDR("100.64.0.0/10")
	_, ula, _ := net.ParseCIDR("fd7a:115c:a1e0::/48")
	var ev []string
	for name, list := range addrs {
		for _, a := range list {
			ip, _, err := net.ParseCIDR(a)
			if err != nil {
				continue
			}
			if cgnat.Contains(ip) || ula.Contains(ip) {
				ev = append(ev, "network interface "+name+" holds a Tailscale address")
				break
			}
		}
	}
	return ev
}
