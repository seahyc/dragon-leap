package dragond

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"time"
)

// Minimal views of the pinned engine's LocalAPI. Only fields dragond uses are declared; the
// engine version is pinned, and a compatibility test runs against it.

type LPeer struct {
	ID             string
	PublicKey      string
	HostName       string
	DNSName        string
	OS             string
	TailscaleIPs   []string
	CurAddr        string
	Relay          string
	Online         bool
	LastHandshake  time.Time
	KeyExpiry      *time.Time
	ExitNode       bool
	ExitNodeOption bool
}

type LStatus struct {
	Version        string
	TUN            bool
	BackendState   string
	AuthURL        string
	TailscaleIPs   []string
	Self           *LPeer
	Health         []string
	MagicDNSSuffix string
	CurrentTailnet *struct {
		Name            string
		MagicDNSSuffix  string
		MagicDNSEnabled bool
	}
	Peer map[string]*LPeer
}

type LPrefs struct {
	ControlURL      string
	WantRunning     bool
	AdvertiseRoutes []string
	ExitNodeID      string
	ExitNodeIP      string
	Hostname        string
}

type LDERPMap struct {
	Regions map[string]*struct {
		RegionID   int
		RegionCode string
		Nodes      []struct {
			Name             string
			HostName         string
			IPv4             string
			DERPPort         int
			STUNOnly         bool
			InsecureForTests bool
		}
	}
}

type LPing struct {
	IP             string
	Err            string
	LatencySeconds float64
	Endpoint       string
	PeerRelay      string
	DERPRegionCode string
}

// LocalClient talks to the engine's LocalAPI over its private unix socket.
type LocalClient struct {
	hc *http.Client
}

func NewLocalClient(socket string) *LocalClient {
	return &LocalClient{hc: &http.Client{Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", socket)
		},
	}}}
}

func (c *LocalClient) call(ctx context.Context, method, path string, out any) error {
	req, err := http.NewRequestWithContext(ctx, method, "http://local-tailscaled.sock"+path, nil)
	if err != nil {
		return err
	}
	resp, err := c.hc.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if resp.StatusCode != 200 {
		return fmt.Errorf("engine %s %s: %d %s", method, path, resp.StatusCode, string(b))
	}
	if out != nil {
		return json.Unmarshal(b, out)
	}
	return nil
}

func (c *LocalClient) Status(ctx context.Context) (*LStatus, error) {
	var s LStatus
	return &s, c.call(ctx, "GET", "/localapi/v0/status", &s)
}

func (c *LocalClient) Prefs(ctx context.Context) (*LPrefs, error) {
	var p LPrefs
	return &p, c.call(ctx, "GET", "/localapi/v0/prefs", &p)
}

func (c *LocalClient) DERPMap(ctx context.Context) (*LDERPMap, error) {
	var m LDERPMap
	return &m, c.call(ctx, "GET", "/localapi/v0/derpmap", &m)
}

func (c *LocalClient) Ping(ctx context.Context, ip string) (*LPing, error) {
	var p LPing
	return &p, c.call(ctx, "POST", "/localapi/v0/ping?type=disco&ip="+url.QueryEscape(ip), &p)
}

// DNSResolves asks the engine's own resolver for an A record; true if it answered NOERROR with
// at least one answer. The answer is a DNS wire message.
func (c *LocalClient) DNSResolves(ctx context.Context, name string) (bool, error) {
	var r struct{ Bytes string }
	if err := c.call(ctx, "GET", "/localapi/v0/dns-query?type=A&name="+url.QueryEscape(name), &r); err != nil {
		return false, err
	}
	b, err := base64.StdEncoding.DecodeString(r.Bytes)
	if err != nil || len(b) < 12 {
		return false, fmt.Errorf("bad DNS answer")
	}
	rcode, an := b[3]&0x0f, int(b[6])<<8|int(b[7])
	return rcode == 0 && an > 0, nil
}
