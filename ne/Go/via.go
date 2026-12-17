// A tunnel inside a tunnel ("home via office"). The outer WireGuard device lives only in this
// process, on a userspace network stack: it is never a network interface, so the Mac cannot route
// anything into it. Its one job is to carry the inner tunnel's encrypted packets to the inner
// tunnel's endpoint. The outer exit's gateway therefore sees WireGuard packets to that endpoint and
// nothing else: no DNS, no destinations. If the outer tunnel fails, the inner one has no other road
// (it never opens a socket on the real network), so traffic stops rather than going round it.
//
// Copied into WireGuardKitGo by scripts/fetch-wireguardkit.sh.
package main

import "C"

import (
	"errors"
	"net"
	"net/netip"
	"strings"
	"sync"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

type viaConfig struct {
	uapi  string
	addrs []netip.Addr
	mtu   int
}

var (
	viaMu      sync.Mutex
	viaPending *viaConfig     // what the next wgTurnOn should go through, or nil
	viaOuter   *device.Device // the running outer device, or nil
)

// wgSetVia says what the next tunnel goes through: the outer exit's UAPI settings (its peer's
// allowed_ip being the inner endpoint only), its interface addresses (comma separated) and MTU.
// Empty settings mean no outer tunnel. Returns 0, or -1 if the addresses cannot be used.
//
//export wgSetVia
func wgSetVia(settings, addresses *C.char, mtu int32) int32 {
	return setVia(C.GoString(settings), C.GoString(addresses), int(mtu))
}

func setVia(uapi, addresses string, mtu int) int32 {
	viaMu.Lock()
	defer viaMu.Unlock()
	viaPending = nil
	if uapi == "" {
		return 0
	}
	cfg := &viaConfig{uapi: uapi, mtu: mtu}
	for _, s := range strings.Split(addresses, ",") {
		s, _, _ = strings.Cut(strings.TrimSpace(s), "/")
		if a, err := netip.ParseAddr(s); err == nil && a.Is4() {
			cfg.addrs = append(cfg.addrs, a)
		}
	}
	if len(cfg.addrs) == 0 || mtu < 576 {
		// Refuse to start rather than start the inner tunnel without its outer one.
		cfg.uapi = ""
		viaPending = cfg
		return -1
	}
	viaPending = cfg
	return 0
}

// innerBind is how the tunnel about to start reaches its peer: ordinary UDP sockets, or, when an
// outer tunnel is pending, UDP sockets that exist only inside that outer tunnel.
func innerBind(logger *device.Logger) (conn.Bind, error) {
	viaMu.Lock()
	defer viaMu.Unlock()
	closeViaLocked()
	cfg := viaPending
	if cfg == nil {
		return conn.NewStdNetBind(), nil
	}
	if cfg.uapi == "" {
		return nil, errors.New("the outer tunnel's settings are unusable")
	}
	tun, stack, err := netstack.CreateNetTUN(cfg.addrs, nil, cfg.mtu)
	if err != nil {
		return nil, err
	}
	outer := device.NewDevice(tun, conn.NewStdNetBind(), &device.Logger{
		Verbosef: func(f string, a ...any) { logger.Verbosef("outer: "+f, a...) },
		Errorf:   func(f string, a ...any) { logger.Errorf("outer: "+f, a...) },
	})
	if err := outer.IpcSet(cfg.uapi); err != nil {
		outer.Close()
		return nil, err
	}
	if err := outer.Up(); err != nil {
		outer.Close()
		return nil, err
	}
	viaOuter = outer
	return &viaBind{stack: stack, local: cfg.addrs[0]}, nil
}

func closeVia() {
	viaMu.Lock()
	defer viaMu.Unlock()
	closeViaLocked()
}

func closeViaLocked() {
	if viaOuter != nil {
		viaOuter.Close()
		viaOuter = nil
	}
}

// bumpVia gives the outer tunnel fresh sockets after the Mac changes network.
func bumpVia() {
	viaMu.Lock()
	outer := viaOuter
	viaMu.Unlock()
	if outer != nil {
		if err := outer.BindUpdate(); err == nil {
			outer.SendKeepalivesToPeersWithCurrentKeypair()
		}
	}
}

// viaBind is a conn.Bind whose UDP socket is on the outer tunnel's network stack (IPv4).
type viaBind struct {
	stack  *netstack.Net
	local  netip.Addr
	mu     sync.Mutex
	socket net.PacketConn
}

func (b *viaBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.socket != nil {
		return nil, 0, conn.ErrBindAlreadyOpen
	}
	s, err := b.stack.ListenUDPAddrPort(netip.AddrPortFrom(b.local, port))
	if err != nil {
		return nil, 0, err
	}
	b.socket = s
	actual := port
	if a, err := netip.ParseAddrPort(s.LocalAddr().String()); err == nil {
		actual = a.Port()
	}
	receive := func(packets [][]byte, sizes []int, eps []conn.Endpoint) (int, error) {
		n, from, err := s.ReadFrom(packets[0])
		if err != nil {
			b.mu.Lock()
			closed := b.socket != s
			b.mu.Unlock()
			if closed {
				return 0, net.ErrClosed
			}
			return 0, err
		}
		ap, err := netip.ParseAddrPort(from.String())
		if err != nil {
			return 0, err
		}
		sizes[0] = n
		eps[0] = &conn.StdNetEndpoint{AddrPort: ap}
		return 1, nil
	}
	return []conn.ReceiveFunc{receive}, actual, nil
}

func (b *viaBind) Close() error {
	b.mu.Lock()
	s := b.socket
	b.socket = nil
	b.mu.Unlock()
	if s == nil {
		return nil
	}
	return s.Close()
}

func (b *viaBind) Send(bufs [][]byte, ep conn.Endpoint) error {
	b.mu.Lock()
	s := b.socket
	b.mu.Unlock()
	if s == nil {
		return net.ErrClosed
	}
	to, err := netip.ParseAddrPort(ep.DstToString())
	if err != nil {
		return err
	}
	for _, buf := range bufs {
		if _, err := s.WriteTo(buf, net.UDPAddrFromAddrPort(to)); err != nil {
			return err
		}
	}
	return nil
}

func (b *viaBind) ParseEndpoint(s string) (conn.Endpoint, error) {
	ap, err := netip.ParseAddrPort(s)
	if err != nil {
		return nil, err
	}
	if !ap.Addr().Is4() {
		return nil, errors.New("through another tunnel, the endpoint must be IPv4")
	}
	return &conn.StdNetEndpoint{AddrPort: ap}, nil
}

func (b *viaBind) SetMark(uint32) error { return nil }
func (b *viaBind) BatchSize() int       { return 1 }
