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

    // MARK: loss and upload (per route: exit, road and anything it goes through)

    /// The key loss and upload are kept under: the running exit plus what it goes through, so WARP
    /// through the office and WARP through home don't share numbers. (A relay road is its own exit.)
    static func routeKey(exit: String, via: String?) -> String { via.map { "\(exit)>\($0)" } ?? exit }

    /// Fold a light check's loss into the stored figure: the latest sample counts half, so one
    /// unlucky burst moves it but doesn't define it.
    static func blendLoss(old: Int?, sample: Int) -> Int {
        guard let old else { return sample }
        return Int((Double(old) + Double(sample)) / 2)
    }

    /// Packet sizes (IP bytes) for the loss-by-size sweep: a few smaller ones and the size in use.
    static func sweepSizes(current: Int) -> [Int] {
        (([200, 500, 800, 1000, 1200].filter { $0 < current - 40 }) + [current]).sorted()
    }

    /// Worth a sweep? Only when something is being lost: either 20 small pings or the bigger ones.
    static func sweepDue(small: Int, big: Double) -> Bool { small >= 2 || big >= 2 }

    enum LossShape: String { case none, flat, grows }

    /// What the curve of loss by size says (percent per size): nothing lost, the same at every size
    /// (loss per packet, so lower MTU or repair packets help the same way), or more on big packets
    /// (a size-based limit, so a lower MTU helps). 150 pings a size is only good to about 2 points,
    /// so "grows" needs 3 points between the smallest and the biggest size.
    static func lossShape(_ curve: [Int: Double]) -> LossShape {
        guard let lo = curve.keys.min(), let hi = curve.keys.max(), let top = curve.values.max(), top >= 1 else { return .none }
        return curve[hi]! - curve[lo]! >= 3 ? .grows : .flat
    }

    /// What one TCP stream can reach over a road with this round trip and loss (Mathis et al.: rate is
    /// about 1.22 x MSS / (RTT x sqrt(loss))), in KB/s. Nil when nothing is lost (the formula has no limit).
    static func streamCeilingKBps(mtu: Int, rttMs: Int, lossPct: Double) -> Int? {
        guard lossPct > 0, rttMs > 0, mtu > 40 else { return nil }
        return Int(1.22 * Double(mtu - 40) / (Double(rttMs) / 1000 * (lossPct / 100).squareRoot()) / 1000)
    }

    /// Measure the 1.5 MB upload again? Daily; sooner when loss has moved by 10 points or more since
    /// that upload (the road changed), at most every 10 minutes; never on a phone hotspot.
    static func uploadDue(now: Double, uploadAt: Double?, lossAtUpload: Int?, loss: Int, metered: Bool) -> Bool {
        guard !metered else { return false }
        guard let uploadAt else { return true }
        if now - uploadAt >= 86400 { return true }
        guard let lossAtUpload else { return now - uploadAt >= 600 }   // older entries: refresh once
        return abs(lossAtUpload - loss) >= 10 && now - uploadAt >= 600
    }

    /// Bytes in the download test: big enough to get past TCP's slow start on a fast road.
    static let downloadBytes = 5_000_000

    /// Entries from before downloads were measured: fill the download in once (not on a hotspot),
    /// without waiting a day for the upload rule.
    static func downloadMissing(uploadAt: Double?, downloadAt: Double?, metered: Bool) -> Bool {
        !metered && uploadAt != nil && downloadAt == nil
    }

    /// A speed for people: "550 KB/s", "2.1 MB/s", "12 MB/s".
    static func rate(_ kbps: Int) -> String {
        if kbps < 1000 { return "\(kbps) KB/s" }
        let mb = Double(kbps) / 1000
        return mb < 10 ? String(format: "%.1f MB/s", mb) : "\(Int(mb.rounded())) MB/s"
    }

    /// A measurement counts only if one and the same tunnel connection carried it from start to
    /// finish. 14 Dec: an upload started on the relay exit finished after a switch to DE Home and was
    /// filed under the relay (16 KB/s instead of 630).
    static func sameConnection(start: (exit: String, connectedAt: Double?), end: (exit: String, connectedAt: Double?)) -> Bool {
        start.exit == end.exit && start.connectedAt != nil && start.connectedAt == end.connectedAt
    }
}
