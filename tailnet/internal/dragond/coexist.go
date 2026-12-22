package dragond

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Coexistence says whether another Tailscale-style overlay already owns this host's interface
// and routing rules. Two engines on one host collide on the policy-routing table, its
// firewall marks and chains, so dragond never stacks silently: with a foreign overlay present
// it runs the engine in userspace-networking mode, which touches no routes, rules or DNS.
type Coexistence struct {
	ForeignTailscale bool     `json:"foreign_tailscale"`
	Evidence         []string `json:"evidence"`
	Mode             string   `json:"mode"`
	Note             string   `json:"note"`
}

// DetectForeign inspects root ("" for the live system) for another Tailscale. ownSocket is
// our engine's socket path, used to recognise our own child process.
func DetectForeign(root, ownSocket string) []string {
	var ev []string
	if ents, err := os.ReadDir(filepath.Join(root, "/sys/class/net")); err == nil {
		for _, e := range ents {
			if strings.HasPrefix(e.Name(), "tailscale") {
				ev = append(ev, "network interface "+e.Name())
			}
		}
	}
	if ents, err := os.ReadDir(filepath.Join(root, "/proc")); err == nil {
		for _, e := range ents {
			if e.Name() == "" || e.Name()[0] < '0' || e.Name()[0] > '9' {
				continue
			}
			comm, err := os.ReadFile(filepath.Join(root, "/proc", e.Name(), "comm"))
			if err != nil || strings.TrimSpace(string(comm)) != "tailscaled" {
				continue
			}
			cmd, _ := os.ReadFile(filepath.Join(root, "/proc", e.Name(), "cmdline"))
			if ownSocket != "" && strings.Contains(string(cmd), ownSocket) {
				continue // our own engine
			}
			ev = append(ev, "tailscaled process "+e.Name())
		}
	}
	return ev
}

// ResolveMode picks tun or userspace. An explicit "tun" with a foreign overlay present is
// refused rather than stacked.
func ResolveMode(want string, foreign []string, isRoot, haveTunDev bool) (string, string, error) {
	switch want {
	case "userspace":
		return "userspace", "userspace networking requested", nil
	case "tun":
		if len(foreign) > 0 {
			return "", "", fmt.Errorf("engine.mode=tun but another Tailscale is present (%s): two engines on one host collide on routes and firewall marks; use mode auto or userspace", strings.Join(foreign, ", "))
		}
		if !isRoot || !haveTunDev {
			return "", "", fmt.Errorf("engine.mode=tun needs root and /dev/net/tun")
		}
		return "tun", "", nil
	}
	if len(foreign) > 0 {
		return "userspace", "another Tailscale owns this host's interface and routes, so DragonLeap runs in userspace mode and changes no routes or DNS; reach the tailnet through the local SOCKS5 proxy", nil
	}
	if isRoot && haveTunDev {
		return "tun", "", nil
	}
	return "userspace", "no root or /dev/net/tun, so DragonLeap runs in userspace mode", nil
}
