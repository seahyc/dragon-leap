// A tunnel inside a tunnel ("DE Home via DE Office"): the decisions, with nothing else attached so
// they can be tested on their own (ne/Tests/chain_test.swift). The tunnel itself is ne/Go/via.go.
import Foundation

enum Chain {
    /// The outer tunnel's packet size when none has been measured: 1360 + WireGuard's 60 = 1420.
    static let outerMTU = 1360

    /// The inner packets must fit inside the outer ones. 1280 is the least IPv6 allows on an interface.
    static func innerMTU(outer: Int, configured: Int?) -> Int {
        max(min(configured ?? outer - 80, outer - 80), 1280)
    }

    static func address(_ s: String) -> UInt32? {
        var a = in_addr()
        return inet_pton(AF_INET, s, &a) == 1 ? UInt32(bigEndian: a.s_addr) : nil
    }

    static func covers(_ cidr: String, _ ip: String) -> Bool {
        let p = cidr.split(separator: "/")
        guard p.count == 2, let bits = Int(p[1]), (0...32).contains(bits), let net = address(String(p[0])), let host = address(ip) else { return false }
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
        return net & mask == host & mask
    }

    /// Do two IPv4 networks share any address? (One contains the other, or they are the same.)
    static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = a.split(separator: "/"), y = b.split(separator: "/")
        guard x.count == 2, y.count == 2, let bx = Int(x[1]), let by = Int(y[1]), (0...32).contains(bx), (0...32).contains(by),
              let ax = address(String(x[0])), let ay = address(String(y[0])) else { return false }
        let bits = min(bx, by)
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
        return ax & mask == ay & mask
    }

    /// The home link's routes that this network already owns (an office whose LAN uses the same
    /// numbers as home). Sending them into the tunnel would cut the Mac off from that LAN.
    static func colliding(routes: [String], local: [String]) -> [String] {
        routes.filter { r in local.contains { overlaps(r, $0) } }
    }

    /// The direct (skip-the-exit) prefixes, without any that would take a protected address with them:
    /// the inner tunnel's resolvers must never leave the Mac outside the tunnel.
    static func direct(_ prefixes: [String], protecting ips: [String]) -> [String] {
        prefixes.filter { p in !ips.contains { covers(p, $0) } }
    }

    /// The inner exit's resolvers. One that sits on a network this Mac is plugged into (192.168.1.1 at
    /// home and also the local router here) would be asked directly, so it is dropped.
    static func dns(_ servers: [String], localPrefixes: [String], fallback: [String]) -> [String] {
        let usable = servers.filter { s in !localPrefixes.contains { covers($0, s) } }
        return usable.isEmpty ? fallback : usable
    }

    /// Why `exit` cannot go through `through`, or nil if it can. One level only.
    static func refusal(exit: String, through: String, exits: [String], vias: [String: String]) -> String? {
        if !exits.contains(exit) { return "no exit named \(exit)" }
        if !exits.contains(through) { return "no exit named \(through)" }
        if exit == through { return "\(exit) cannot go through itself" }
        if let further = vias[through] { return "\(through) itself goes through \(further); only one level is supported" }
        if let user = vias.first(where: { $0.value == exit && $0.key != through })?.key { return "\(user) goes through \(exit); only one level is supported" }
        return nil
    }
}
