// Tests for ne/App/EndpointFamily.swift. Run: tests/swift/run.sh (macOS, needs swiftc).
import Foundation

var failures = 0
func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { failures += 1; print("FAIL line \(line): \(what)") }
}

typealias F = EndpointFamily
let e6 = "home6.example.com:51820"

// useIPv6: needs an IPv6 endpoint, a network with global IPv6, and no failure here in the last day
expect(F.useIPv6(endpoint6: e6, hasGlobalIPv6: true, failedAt: nil, now: 1000), "IPv6 network, endpoint, no failure")
expect(!F.useIPv6(endpoint6: e6, hasGlobalIPv6: false, failedAt: nil, now: 1000), "no IPv6 on this network")
expect(!F.useIPv6(endpoint6: nil, hasGlobalIPv6: true, failedAt: nil, now: 1000), "exit has no IPv6 endpoint")
expect(!F.useIPv6(endpoint6: "", hasGlobalIPv6: true, failedAt: nil, now: 1000), "empty endpoint")
expect(!F.useIPv6(endpoint6: e6, hasGlobalIPv6: true, failedAt: 1000 - 3600, now: 1000), "failed an hour ago: IPv4")
expect(F.useIPv6(endpoint6: e6, hasGlobalIPv6: true, failedAt: 1000 - 90_000, now: 1000), "failed over a day ago: try again")

// shouldFallBack: give IPv6 8 s for a handshake
expect(!F.shouldFallBack(connectedFor: 5, handshakeAge: nil), "too early to judge")
expect(F.shouldFallBack(connectedFor: 9, handshakeAge: nil), "no handshake after 8 s")
expect(!F.shouldFallBack(connectedFor: 9, handshakeAge: 3), "handshake arrived")
expect(F.shouldFallBack(connectedFor: 600, handshakeAge: 400), "handshakes stopped")

// endpoint6(fromFile:): a comment line, any spacing or case
let file = "[Interface]\nPrivateKey = x\n# Endpoint6 = home6.example.com:51820\n[Peer]\nEndpoint = 1.2.3.4:51820\n"
expect(F.endpoint6(fromFile: file) == e6, "comment line")
expect(F.endpoint6(fromFile: "#endpoint6=[2401:db8::1]:51820") == "[2401:db8::1]:51820", "compact, literal address")
expect(F.endpoint6(fromFile: "[Peer]\nEndpoint = 1.2.3.4:51820") == nil, "none")
expect(F.endpoint6(fromFile: "# Endpoint6 =") == nil, "empty value")

// isGlobalIPv6: 2000::/3 only
expect(F.isGlobalIPv6("2401:7400:c000:2::13b"), "M1 WAN address")
expect(!F.isGlobalIPv6("fe80::406:afbc:c2aa:6fea%en0"), "link-local")
expect(!F.isGlobalIPv6("fd7a:115c:a1e0::b239:e071"), "ULA (Tailscale)")
expect(!F.isGlobalIPv6("::1") && !F.isGlobalIPv6("192.168.1.1"), "loopback, IPv4")

// hasDefaultRoute: a default out of the physical interface, not a tunnel
let routes = """
Destination                             Gateway                                 Flags               Netif Expire
default                                 fe80::%utun1                            UGcIg               utun1
default                                 fe80::1%en0                             UGcg                en0
"""
expect(F.hasDefaultRoute(netstat: routes, interface: "en0"), "default via en0")
expect(!F.hasDefaultRoute(netstat: routes, interface: "en1"), "not via en1")
expect(!F.hasDefaultRoute(netstat: "default fe80::%utun1 UGcIg utun1", interface: "en0"), "only tunnel defaults")

print(failures == 0 ? "EndpointFamily: all passed" : "EndpointFamily: \(failures) failed")
exit(failures == 0 ? 0 : 1)
