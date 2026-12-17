// Real WireGuard devices in one process: a client, a stand-in for the outer exit's gateway, and the
// inner end (home). The gateway only relays, so what it records is what a real one could record.
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

const secret = "very-private-destination.example"

var quiet = &device.Logger{Verbosef: device.DiscardLogf, Errorf: device.DiscardLogf}

func keys(t *testing.T) (priv, pub string) {
	var k [32]byte
	if _, err := rand.Read(k[:]); err != nil {
		t.Fatal(err)
	}
	k[0] &= 248
	k[31] = k[31]&127 | 64
	p, err := curve25519.X25519(k[:], curve25519.Basepoint)
	if err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(k[:]), hex.EncodeToString(p)
}

func node(t *testing.T, addr string, mtu int, bind conn.Bind, uapi string) (*device.Device, *netstack.Net) {
	tun, stack, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(addr)}, nil, mtu)
	if err != nil {
		t.Fatal(err)
	}
	d := device.NewDevice(tun, bind, quiet)
	if err := d.IpcSet(uapi); err != nil {
		t.Fatal(err)
	}
	if err := d.Up(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(d.Close)
	return d, stack
}

func field(t *testing.T, d *device.Device, key string) string {
	s, err := d.IpcGet()
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range strings.Split(s, "\n") {
		if v, ok := strings.CutPrefix(line, key+"="); ok {
			return v
		}
	}
	return ""
}

type seen struct {
	mu        sync.Mutex
	packets   int
	other     int // packets that are not WireGuard messages
	readable  bool
	fromAddrs map[string]bool
}

// relay is the gateway's forwarding: UDP arriving for home on its side goes on to home's real port.
func relay(t *testing.T, stack *netstack.Net, listen string, homePort int, s *seen) {
	in, err := stack.ListenUDPAddrPort(netip.MustParseAddrPort(listen))
	if err != nil {
		t.Fatal(err)
	}
	out, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: homePort})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { in.Close(); out.Close() })
	var mu sync.Mutex
	var client net.Addr
	go func() {
		buf := make([]byte, 65535)
		for {
			n, from, err := in.ReadFrom(buf)
			if err != nil {
				return
			}
			mu.Lock()
			client = from
			mu.Unlock()
			s.mu.Lock()
			s.packets++
			if n < 4 || buf[0] < 1 || buf[0] > 4 || buf[1]|buf[2]|buf[3] != 0 {
				s.other++
			}
			if bytes.Contains(buf[:n], []byte(secret)) {
				s.readable = true
			}
			s.mu.Unlock()
			out.Write(buf[:n])
		}
	}()
	go func() {
		buf := make([]byte, 65535)
		for {
			n, err := out.Read(buf)
			if err != nil {
				return
			}
			mu.Lock()
			to := client
			mu.Unlock()
			if to != nil {
				in.WriteTo(buf[:n], to)
			}
		}
	}()
}

func get(stack *netstack.Net, path string, wait time.Duration) ([]byte, error) {
	client := &http.Client{Timeout: wait, Transport: &http.Transport{DisableKeepAlives: true,
		DialContext: func(ctx context.Context, _, addr string) (net.Conn, error) {
			return stack.DialContextTCPAddrPort(ctx, netip.MustParseAddrPort(addr))
		}}}
	r, err := client.Get("http://10.2.0.1:80/" + path)
	if err != nil {
		return nil, err
	}
	defer r.Body.Close()
	return io.ReadAll(r.Body)
}

func TestTunnelInsideTunnel(t *testing.T) {
	homePriv, homePub := keys(t)
	officePriv, officePub := keys(t)
	outerPriv, outerPub := keys(t)
	innerPriv, innerPub := keys(t)

	home, homeStack := node(t, "10.2.0.1", 1420, conn.NewStdNetBind(),
		fmt.Sprintf("private_key=%s\nlisten_port=0\npublic_key=%s\nallowed_ip=10.2.0.2/32\n", homePriv, innerPub))
	homePort, _ := strconv.Atoi(field(t, home, "listen_port"))
	ln, err := homeStack.ListenTCPAddrPort(netip.MustParseAddrPort("10.2.0.1:80"))
	if err != nil {
		t.Fatal(err)
	}
	big := bytes.Repeat([]byte("x"), 4<<20)
	go http.Serve(ln, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/big" {
			w.Write(big)
			return
		}
		io.WriteString(w, "hello from "+r.URL.Path[1:])
	}))

	office, officeStack := node(t, "10.1.0.1", 1420, conn.NewStdNetBind(),
		fmt.Sprintf("private_key=%s\nlisten_port=0\npublic_key=%s\nallowed_ip=10.1.0.2/32\n", officePriv, outerPub))
	officePort := field(t, office, "listen_port")
	s := &seen{}
	relay(t, officeStack, "10.1.0.1:51820", homePort, s)

	// The client, through the same calls the tunnel extension makes.
	outer := fmt.Sprintf("private_key=%s\npublic_key=%s\nendpoint=127.0.0.1:%s\nallowed_ip=10.1.0.1/32\n", outerPriv, officePub, officePort)
	if rc := setVia(outer, "10.1.0.2/32", 1420); rc != 0 {
		t.Fatal("setVia", rc)
	}
	t.Cleanup(func() { closeVia(); setVia("", "", 0) })
	bind, err := innerBind(quiet)
	if err != nil {
		t.Fatal(err)
	}
	inner, client := node(t, "10.2.0.2", 1340, bind,
		fmt.Sprintf("private_key=%s\npublic_key=%s\nendpoint=10.1.0.1:51820\nallowed_ip=0.0.0.0/0\n", innerPriv, homePub))

	body, err := get(client, secret, 10*time.Second)
	if err != nil || string(body) != "hello from "+secret {
		t.Fatalf("through both tunnels: %q %v", body, err)
	}
	start := time.Now()
	body, err = get(client, "big", 60*time.Second)
	if err != nil || len(body) != len(big) {
		t.Fatalf("4 MB through both tunnels: %d bytes, %v", len(body), err)
	}
	t.Logf("4 MB in %v (in-process)", time.Since(start).Round(time.Millisecond))

	s.mu.Lock()
	t.Logf("gateway saw %d packets, %d not WireGuard, destination readable: %v", s.packets, s.other, s.readable)
	if s.packets == 0 || s.other != 0 || s.readable {
		t.Fatal("the gateway must see only encrypted WireGuard packets to home")
	}
	s.mu.Unlock()
	// Home only ever hears from the relay, never from the client's own socket.
	if got := field(t, home, "endpoint"); !strings.HasPrefix(got, "127.0.0.1:") || field(t, inner, "endpoint") != "10.1.0.1:51820" {
		t.Fatalf("unexpected endpoints: home sees %s", got)
	}

	// A network change gives both tunnels new sockets and traffic carries on.
	bumpVia()
	if err := inner.BindUpdate(); err != nil {
		t.Fatal("inner BindUpdate:", err)
	}
	if _, err := get(client, "again", 15*time.Second); err != nil {
		t.Fatal("after new sockets:", err)
	}

	// Fail closed: the outer tunnel dies, and nothing reaches home by any other road.
	office.Close()
	time.Sleep(300 * time.Millisecond)
	before := field(t, home, "rx_bytes")
	if _, err := get(client, "after", 8*time.Second); err == nil {
		t.Fatal("request succeeded without the outer tunnel")
	}
	if after := field(t, home, "rx_bytes"); after != before {
		t.Fatalf("home received %s -> %s bytes with the outer tunnel down", before, after)
	}
}

func TestNoOuterTunnelUsesOrdinarySockets(t *testing.T) {
	setVia("", "", 0)
	b, err := innerBind(quiet)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := b.(*viaBind); ok || viaOuter != nil {
		t.Fatal("no outer tunnel was asked for")
	}
}

func TestUnusableOuterSettingsRefuseToStart(t *testing.T) {
	t.Cleanup(func() { setVia("", "", 0) })
	if rc := setVia("private_key=00\n", "fd00::1/128", 1420); rc == 0 {
		t.Fatal("no IPv4 address must be refused")
	}
	if _, err := innerBind(quiet); err == nil {
		t.Fatal("must not fall back to ordinary sockets")
	}
}
