// What the tunnel should be doing on this network: pure rules, no I/O, so they are tested on their own
// (ios/Tests/plan_test.swift). The tunnel extension feeds in what it sees and acts on the answer.
//
// The idea, from the Mac engine (never break what works underneath someone): routes that collide with
// the network the phone is standing on would cut that network off, so they are left out, and a tunnel
// with nothing left to carry is parked. Parked means the extension keeps running (it still talks to the
// control plane) but WireGuard is stopped and no route points at it.
import Foundation

enum NetType: String, Codable { case cellular, wifi, none }

struct Settings: Codable, Equatable {
    var enabled = true            // `down` parks the tunnel everywhere until `up`
    var mode = "split"            // "split": only the profile's routes; "full": everything
    var cellular = true           // on-demand: engage on cellular
    var wifi = false              // on-demand: engage on Wi-Fi (any Wi-Fi: a network that collides is still left alone)
    var exit: String?             // which exit of the profile; nil = the profile's default
    var hold = false              // `up` engages now whatever the policy says, until the network changes
    var power = "saver"           // "saver" or "baseline": how often the phone wakes its radio (Shared/Power.swift)
    var telemetry = true          // report battery, wake and CPU counters with the status (opt-out)

    init() {}
    // Settings saved by an older build lack the newer keys: keep what is there, default the rest.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Settings()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? d.mode
        cellular = try c.decodeIfPresent(Bool.self, forKey: .cellular) ?? d.cellular
        wifi = try c.decodeIfPresent(Bool.self, forKey: .wifi) ?? d.wifi
        exit = try c.decodeIfPresent(String.self, forKey: .exit)
        hold = try c.decodeIfPresent(Bool.self, forKey: .hold) ?? d.hold
        power = try c.decodeIfPresent(String.self, forKey: .power) ?? d.power
        telemetry = try c.decodeIfPresent(Bool.self, forKey: .telemetry) ?? d.telemetry
    }
}

enum Plan: Equatable {
    case park(reason: String)
    case tunnel(mode: String, routes: [String])

    var isParked: Bool { if case .park = self { return true } else { return false } }
}

enum Planner {
    /// `local`: the IPv4 networks the phone is directly on (not the tunnel), as CIDR strings.
    static func decide(_ s: Settings, net: NetType, local: [String], splitRoutes: [String], hasProfile: Bool) -> Plan {
        guard hasProfile else { return .park(reason: "no profile yet") }
        guard s.enabled else { return .park(reason: "turned down") }
        guard net != .none else { return .park(reason: "offline") }
        let wanted = s.hold || (net == .cellular ? s.cellular : s.wifi)
        guard wanted else { return .park(reason: "on-demand is off for \(net.rawValue)") }
        let clashing = splitRoutes.filter { r in local.contains { overlaps(r, $0) } }
        if s.mode == "full" {
            // A full tunnel on a network whose own subnet the profile routes (a home or office LAN) would
            // send the phone's replies to the machines next to it into the tunnel.
            return clashing.isEmpty ? .tunnel(mode: "full", routes: ["0.0.0.0/0"])
                                    : .park(reason: "full mode would cut off this network's own subnet \(clashing[0])")
        }
        let routes = splitRoutes.filter { !clashing.contains($0) }
        return routes.isEmpty ? .park(reason: "every split route collides with this network") : .tunnel(mode: "split", routes: routes)
    }

    static func parse(_ cidr: String) -> (net: UInt32, bits: Int)? {
        let p = cidr.split(separator: "/")
        guard p.count == 2, let bits = Int(p[1]), (0...32).contains(bits) else { return nil }
        var a = in_addr()
        guard inet_pton(AF_INET, String(p[0]), &a) == 1 else { return nil }
        let ip = UInt32(bigEndian: a.s_addr)
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << UInt32(32 - bits)
        return (ip & mask, bits)
    }

    /// Do two IPv4 networks share any address? One contains the other, or they are equal.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        guard let x = parse(a), let y = parse(b) else { return false }
        let bits = min(x.bits, y.bits)
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << UInt32(32 - bits)
        return x.net & mask == y.net & mask
    }
}
