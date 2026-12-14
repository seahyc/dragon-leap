// When to measure the packet size, and when to change it. Pure rules, no I/O, so they can be
// tested on their own (tests/swift/PacketPolicyTests.swift).
//
// The largest packet that gets through is set by the narrowest link on the whole road, not just the
// Wi-Fi: the hotel's router, its uplink (PPPoE takes 8 bytes), the ISP. It changes when the Mac
// changes network, and occasionally on the same network (a router reboot, a route change). So:
//  - measure fully after every connect and whenever the network changes;
//  - in between, a light check every 10 minutes (30 on a phone hotspot): a few Don't Fragment
//    pings at the size in use. Every hour, also ask the road whether a bigger size would now fit;
//  - too big: shrink at once. Full-size packets are being dropped, so the tunnel is already broken
//    for big uploads and a 1-2 s reconnect is the fix;
//  - could be bigger: never cut a live session for speed. Use it at the next reconnect, or reconnect
//    when the tunnel has been quiet for a minute (nothing but keepalives), at least two minutes in.
import Foundation

enum PacketPolicy {
    static let floor = 1280      // IPv6's minimum; below this the exit, not the road, is the problem
    static let ceiling = 1420    // WireGuard's usual maximum on a 1500-byte road
    static let overhead = 80     // WireGuard over IPv6, the worst case (IPv4 is 60)
    static let growStep = 20     // smaller gains aren't worth a reconnect

    /// What the tunnel can carry over a road that takes `road` bytes.
    static func room(road: Int) -> Int { min(ceiling, max(floor, road - overhead)) }

    /// Phone hotspots: someone's data plan. Fewer checks, no upload test.
    static func metered(gateway: String?) -> Bool {
        guard let gateway else { return false }
        return ["172.20.10.1", "192.168.43.1"].contains(gateway)
    }

    /// Seconds between light checks.
    static func checkInterval(metered: Bool) -> TimeInterval { metered ? 1800 : 600 }

    /// Seconds between asking the road for a bigger size.
    static func roadInterval(metered: Bool) -> TimeInterval { metered ? 4 * 3600 : 3600 }

    enum Due: Equatable { case none, light, full }

    /// What to measure now. `lastFull`: when this connection was fully measured (nil: not yet);
    /// `lastCheck`: the last light check; `networkChanged`: the Mac is on another network than at
    /// the last measurement.
    static func due(now: Double, connectedAt: Double, lastFull: Double?, lastCheck: Double?,
                    networkChanged: Bool, metered: Bool) -> Due {
        guard now - connectedAt >= 10 else { return .none }          // let the handshake settle
        guard let lastFull, lastFull >= connectedAt else { return .full }
        if networkChanged { return .full }
        return now - (lastCheck ?? lastFull) >= checkInterval(metered: metered) ? .light : .none
    }

    /// Should the light check also ask the road for room above `current`?
    static func askRoad(now: Double, lastRoad: Double?, current: Int, metered: Bool) -> Bool {
        current < ceiling && now - (lastRoad ?? 0) >= roadInterval(metered: metered)
    }

    /// Light check result: did small and full-size Don't Fragment pings come back through the tunnel?
    enum Check: Equatable { case noAnswer, tooBig, fits }

    static func check(small: Bool, full: Bool) -> Check {
        !small ? .noAnswer : (full ? .fits : .tooBig)
    }

    /// Is the tunnel quiet enough to reconnect without anyone noticing? `bytes`: received + sent
    /// over the last `seconds`. Keepalives are 32 bytes every 25 s; a background sync stays under
    /// about 1 KB/s; a call, a page load or an upload is far above it.
    static func quiet(bytes: Int, seconds: Double) -> Bool {
        seconds >= 60 && Double(bytes) / seconds < 1024
    }

    /// Reconnect now to use a bigger size?
    static func growNow(current: Int, target: Int?, connectedFor: Double, quiet: Bool) -> Bool {
        guard let target, target >= current + growStep else { return false }
        return connectedFor >= 120 && quiet
    }
}
