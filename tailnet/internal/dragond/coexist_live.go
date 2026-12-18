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
		return append(ForeignFromPS(string(ps), ownSocket), ForeignFromAddrs(liveAddrs())...)
	}
	return nil
}

// HaveTunDevice says whether this build can bring up a kernel tunnel device. macOS runs in
// userspace mode only for now, so it reports false there.
func HaveTunDevice() bool {
	if runtime.GOOS != "linux" {
		return false
	}
	_, err := os.Stat("/dev/net/tun")
	return err == nil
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
// daemon, the system or app-store network extension, or the menu bar app. Our own engine
// (its command line names ownSocket) is skipped.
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
		case strings.HasPrefix(base, "io.tailscale.ipn.") && strings.HasSuffix(base, "network-extension"),
			base == "IPNExtension":
			ev = append(ev, "Tailscale network extension "+pid)
		}
	}
	return ev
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
