// Packet size (MTU), worked out per network and exit, and the exit's packet loss.
//
// Why: a tunnel whose packets are too big for the road loses every full-size packet. Small requests
// work and big ones (image uploads, long prompts) hang, the "curl works, the agent fails" failure.
// Too small wastes speed. WireGuardKit uses 1280 on macOS unless the exit's config sets `MTU =`,
// and the app writes that config at connect time, so no tunnel-extension change is needed.
//
// When to measure and when to change the size: PacketPolicy.swift. How:
//  - Full (after a connect, or on a new network):
//    1. Road: the largest packet the physical network carries to the exit's front door (pings with
//       Don't Fragment set, binary search; a public host if the endpoint ignores pings). The tunnel
//       could carry that minus 80 bytes (WireGuard over IPv6, the worst case), capped at 1420.
//    2. Check: full-size Don't Fragment pings through the tunnel at the size in use. If small ones
//       come back and full-size ones don't, the size is too big: search down for the largest that works.
//    3. Loss and round trip through the tunnel (20 pings), and once a day per network and exit a
//       1.5 MB upload (skipped on hotspots): pings miss some failures that a real upload finds.
//  - Light (every 10 minutes): step 2 only (six small pings), plus, hourly, one road ping just above
//    the size in use; only if that gets through, a road search for the new room.
// Results are kept per network (gateway hardware address) and exit; one exit's result is never used
// for another, and a new network starts fresh.
import Foundation

final class PacketSize {
    struct Fit: Codable {
        var mtu: Int                // the size to use (tunnel interface MTU)
        var road: Int?              // largest packet the physical network carried (bytes, IP)
        var measured: Double
        var shrunk: Bool?           // the size in use was too big when measured
        var checked: Double?        // last light check that confirmed it
        var roadAt: Double?         // last time the road was asked for more room
    }
    struct Quality: Codable {
        var lossPct: Int
        var rttMs: Int?
        var uploadKBps: Int?        // from the last 1.5 MB upload
        var uploadOK: Bool?
        var uploadAt: Double?
        var lossAtUpload: Int?      // loss when that upload ran: a big change means measure again
        var downloadKBps: Int?      // from the last 5 MB download, run with the upload
        var downloadAt: Double?
        var lossBigPct: Double?     // loss of packets as big as the tunnel carries (the small pings above read low when big ones are dropped)
        var lossBySize: [String: Double]?   // percent per packet size, from the last sweep (only run when something is lost)
        var sweptAt: Double?
        var measured: Double
    }
    struct State: Codable {
        var fits: [String: Fit] = [:]           // "network|exit"
        var quality: [String: Quality] = [:]    // "network|exit"
    }

    static let floor = PacketPolicy.floor, ceiling = PacketPolicy.ceiling, overhead = PacketPolicy.overhead
    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/DragonLeap/packets.json")
    private(set) var state = State()
    private var probing = false

    init() {
        if let d = try? Data(contentsOf: Self.file), let s = try? JSONDecoder().decode(State.self, from: d) { state = s }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .prettyPrinted]
        if let d = try? enc.encode(state) { try? d.write(to: Self.file, options: .atomic) }
    }

    /// The network the Mac is on: its gateway's hardware address (stable per network, unlike the
    /// gateway's IP, which many networks share), or the gateway IP. Blocking.
    static func network() -> String? {
        guard let ifname = Engine.physicalInterface(), let gw = Advisor.gateway(ifname) else { return nil }
        let arp = Engine.run("/usr/sbin/arp", ["-n", gw])
        let mac = arp.split(separator: " ").first { $0.split(separator: ":").count == 6 }.map(String.init)
        return mac ?? gw
    }

    /// The size to use for this exit on this network, if measured in the last two weeks.
    func mtu(exit: String, network: String?) -> Int? {
        guard let network, let f = state.fits["\(network)|\(exit)"],
              Date().timeIntervalSince1970 - f.measured < 14 * 86400 else { return nil }
        return f.mtu
    }

    /// The whole measurement for this exit on this network, if any.
    func fit(exit: String, network: String?) -> Fit? {
        network.flatMap { state.fits["\($0)|\(exit)"] }
    }

    /// `exit`: the route key (PacketPolicy.routeKey).
    func quality(exit: String, network: String?) -> Quality? {
        network.flatMap { state.quality["\($0)|\(exit)"] }
    }

    enum Outcome { case tooBig(Int), better(Int), fine, unknown }

    /// Measure the tunnel that is up. `current`: its MTU now. `endpoint`: the exit's front door.
    /// `light`: the quick check, unless the Mac is on another network than `knownNetwork`, which
    /// always gets the full measurement. `done` gets the outcome, the network measured and whether it was the full measurement, on main.
    /// `route`: the key loss and upload go under (PacketPolicy.routeKey). `sizes`: also check the
    /// packet size (not for a tunnel inside another, whose size follows from the outer one).
    /// `still`: asked on main at the end; false (another exit, or the tunnel reconnected meanwhile)
    /// throws the whole measurement away.
    func measure(exit: String, route: String? = nil, sizes: Bool = true, current: Int, endpoint: String?, light: Bool,
                 knownNetwork: String?, still: @escaping () -> Bool = { true },
                 done: @escaping (Outcome, String?, Bool) -> Void) {
        guard !probing else { return }
        probing = true
        DispatchQueue.global(qos: .utility).async {
            let network = Self.network()
            let ifname = Engine.physicalInterface()
            let metered = PacketPolicy.metered(gateway: ifname.flatMap(Advisor.gateway))
            let key = network.map { "\($0)|\(exit)" }
            let qkey = network.map { "\($0)|\(route ?? exit)" }
            let old = key.flatMap { self.state.fits[$0] }
            let now = Date().timeIntervalSince1970
            let full = !light || network == nil || network != knownNetwork || old == nil
            let host = "1.1.1.1"
            var outcome = Outcome.unknown
            var fit = old ?? Fit(mtu: current, measured: now)
            var q: Quality?

            // through the tunnel, at the size in use
            let check = !sizes ? PacketPolicy.Check.noAnswer : PacketPolicy.check(small: Self.replies(host, size: 600, interface: nil),
                                           full: Self.replies(host, size: current, interface: nil) || Self.replies(host, size: current, interface: nil))
            // the road: in full, always; in light, hourly and only if a bigger size might fit
            var road: Int? = full ? nil : old?.road
            func searchRoad(from low: Int) {
                guard let ifname else { return }
                for h in [endpoint, "1.1.1.1", "223.5.5.5"].compactMap({ $0 }) {
                    if let r = Self.largest(host: h, interface: ifname, low: low, high: 1500) { road = r; fit.roadAt = now; return }
                }
            }
            switch check {
            case .noAnswer: break   // the exit isn't answering: not a size problem
            case .tooBig:
                var use = Self.largest(host: host, interface: nil, low: 1000, high: current) ?? Self.floor
                use = max(use, Self.floor)
                if full { searchRoad(from: 1200) }
                outcome = use < current ? .tooBig(use) : .fine
                fit = Fit(mtu: use, road: road, measured: now, shrunk: use < current ? true : nil, checked: now, roadAt: fit.roadAt)
            case .fits:
                if full {
                    searchRoad(from: 1200)
                } else if PacketPolicy.askRoad(now: now, lastRoad: old?.roadAt ?? old?.measured, current: current, metered: metered), ifname != nil {
                    let e = endpoint ?? host
                    let probe = min(1500, current + Self.overhead + PacketPolicy.growStep)
                    if Self.replies(e, size: probe, interface: ifname!) { searchRoad(from: probe) } else { fit.roadAt = now }
                }
                let room = road.map(PacketPolicy.room(road:)) ?? current
                if room >= current + PacketPolicy.growStep { outcome = .better(room) } else { outcome = .fine }
                fit = Fit(mtu: max(room, current), road: road, measured: full ? now : (old?.measured ?? now), shrunk: nil, checked: now, roadAt: fit.roadAt)
            }
            // loss and round trip on every check (20 pings in full, 6 in light, blended), and the
            // 1.5 MB upload when PacketPolicy.uploadDue says the last one is old or the road moved
            let oq = qkey.flatMap { self.state.quality[$0] }
            // The small pings run beside the same number of big ones: loss that grows with size shows
            // only in the big ones.
            var small: (Int, Int?) = (0, nil), bigSample = 0.0
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                if i == 0 { small = Self.loss(host, count: full ? 20 : 6) }
                else { bigSample = Self.lossRate(host, size: current, count: full ? 50 : 15).0 }
            }
            let (sample, rtt) = small
            let lossNow = full ? sample : PacketPolicy.blendLoss(old: oq?.lossPct, sample: sample)
            let bigNow = full ? bigSample : (oq?.lossBigPct.map { ($0 + bigSample) / 2 } ?? bigSample)
            var nq = Quality(lossPct: lossNow, rttMs: rtt ?? oq?.rttMs, uploadKBps: oq?.uploadKBps, uploadOK: oq?.uploadOK,
                             uploadAt: oq?.uploadAt, lossAtUpload: oq?.lossAtUpload,
                             downloadKBps: oq?.downloadKBps, downloadAt: oq?.downloadAt,
                             lossBigPct: bigNow, lossBySize: oq?.lossBySize, sweptAt: oq?.sweptAt, measured: now)
            // Something is being lost: find out how it depends on packet size (all sizes at once, 150 pings each).
            if full && PacketPolicy.sweepDue(small: sample, big: bigSample) && !metered {
                nq.lossBySize = Self.lossSweep(host, sizes: PacketPolicy.sweepSizes(current: current))
                nq.sweptAt = now
            }
            // the 5 MB download rides the same rule (and the same throw-away if the exit changes meanwhile)
            if PacketPolicy.uploadDue(now: now, uploadAt: oq?.uploadAt, lossAtUpload: oq?.lossAtUpload, loss: lossNow, metered: metered)
                || PacketPolicy.downloadMissing(uploadAt: oq?.uploadAt, downloadAt: oq?.downloadAt, metered: metered) {
                let (ok, kbps) = Self.upload()
                nq.uploadOK = ok; nq.uploadKBps = kbps; nq.uploadAt = now; nq.lossAtUpload = lossNow
                nq.downloadKBps = Self.download(); nq.downloadAt = now
            }
            q = nq
            DispatchQueue.main.async {
                self.probing = false
                guard still() else {
                    Engine.log("\(route ?? exit) measurement thrown away: the exit changed or reconnected while it ran")
                    return done(.unknown, network, false)
                }
                if let key {
                    if sizes { if case .unknown = outcome {} else { self.state.fits[key] = fit } }
                    if let q, let qkey { self.state.quality[qkey] = q }
                    self.save()
                }
                Engine.log("\(exit) packet check (\(full ? "full" : "light")) on \(network ?? "?"): in use \(current), \(outcome)")
                done(outcome, network, full)
            }
        }
    }

    // MARK: measurements (blocking)

    /// Does a Don't Fragment ping of `size` bytes (whole IP packet) get an answer? Three tries,
    /// because a lossy road drops some of any size.
    static func replies(_ host: String, size: Int, interface: String?) -> Bool {
        var args = ["-c", "3", "-i", "0.2", "-t", "3", "-D", "-q", "-s", String(size - 28)]
        if let interface { args += ["-b", interface] }
        let r = Engine.run("/sbin/ping", args + [host])
        guard let line = r.split(separator: "\n").first(where: { $0.contains("packets received") }),
              let n = line.split(separator: ",").dropFirst().first?.split(separator: " ").first.flatMap({ Int($0) }) else { return false }
        return n > 0
    }

    /// The largest packet (bytes) in [low, high] that gets through, or nil if `low` doesn't.
    static func largest(host: String, interface: String?, low: Int, high: Int) -> Int? {
        guard replies(host, size: low, interface: interface) else { return nil }
        if replies(host, size: high, interface: interface) { return high }
        var lo = low, hi = high          // lo works, hi doesn't
        while hi - lo > 8 {
            let mid = (lo + hi) / 2
            if replies(host, size: mid, interface: interface) { lo = mid } else { hi = mid }
        }
        return lo
    }

    /// Percent of `count` pings lost at `size` bytes (the whole IP packet, Don't Fragment), to a tenth,
    /// and the average round trip. Pings are 0.2 s apart.
    static func lossRate(_ host: String, size: Int, count: Int) -> (Double, Int?) {
        let r = Engine.run("/sbin/ping", ["-c", String(count), "-i", "0.2", "-t", "8", "-q", "-D", "-s", String(size - 28), host])
        var loss = 100.0, rtt: Int?
        for line in r.split(separator: "\n") {
            if line.contains("packet loss"), let part = line.split(separator: ",").first(where: { $0.contains("packet loss") }),
               let v = Double(part.trimmingCharacters(in: .whitespaces).split(separator: "%").first ?? "") { loss = v }
            if line.contains("min/avg/max"), let nums = line.split(separator: "=").last?.split(separator: "/"), nums.count >= 2 {
                rtt = Double(nums[1].trimmingCharacters(in: .whitespaces)).map { Int($0.rounded()) }
            }
        }
        return (loss, rtt)
    }

    /// Loss per packet size, all sizes at the same time: [size as text: percent].
    static func lossSweep(_ host: String, sizes: [Int], count: Int = 150) -> [String: Double] {
        var out = [Int: Double](), lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: sizes.count) { i in
            let v = lossRate(host, size: sizes[i], count: count).0
            lock.lock(); out[sizes[i]] = v; lock.unlock()
        }
        return Dictionary(uniqueKeysWithValues: out.map { (String($0.key), $0.value) })
    }

    /// Percentage of 20 pings lost, and the average round trip.
    static func loss(_ host: String, count: Int = 20) -> (Int, Int?) {
        let r = Engine.run("/sbin/ping", ["-c", String(count), "-i", "0.2", "-t", "8", "-q", host])
        var loss = 100, rtt: Int?
        for line in r.split(separator: "\n") {
            if line.contains("packet loss"), let pct = line.split(separator: ",").first(where: { $0.contains("packet loss") }) {
                loss = Int(Double(pct.trimmingCharacters(in: .whitespaces).split(separator: "%").first ?? "") ?? 100)
            }
            if line.contains("min/avg/max"), let nums = line.split(separator: "=").last?.split(separator: "/"), nums.count >= 2 {
                rtt = Double(nums[1].trimmingCharacters(in: .whitespaces)).map { Int($0.rounded()) }
            }
        }
        return (loss, rtt)
    }

    /// Download 5 MB through the tunnel (at most 40 s): how fast (KB/s), nil if it failed.
    static func download() -> Int? {
        let out = Engine.run("/usr/bin/curl", ["-s", "-o", "/dev/null", "-m", "40", "-w", "%{http_code} %{size_download} %{time_total}",
                                               "https://speed.cloudflare.com/__down?bytes=\(PacketPolicy.downloadBytes)"])
        let f = out.split(separator: " ")
        guard f.count == 3, f[0] == "200", let got = Double(f[1]), let secs = Double(f[2]), secs > 0, got > 0 else { return nil }
        return Int(got / secs / 1000)
    }

    /// Upload 1.5 MB through the tunnel (at most 40 s): did it finish, and how fast (KB/s)?
    static func upload() -> (Bool, Int?) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dragonleap-upload.bin")
        var bytes = [UInt8](repeating: 0, count: 1_500_000)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }   // incompressible
        guard (try? Data(bytes).write(to: tmp)) != nil else { return (false, nil) }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let out = Engine.run("/usr/bin/curl", ["-s", "-o", "/dev/null", "-m", "40", "-w", "%{http_code} %{size_upload} %{time_total}",
                                               "--data-binary", "@" + tmp.path, "https://speed.cloudflare.com/__up"])
        let f = out.split(separator: " ")
        guard f.count == 3, let sent = Double(f[1]), let secs = Double(f[2]), secs > 0 else { return (false, nil) }
        return (f[0] == "200", Int(sent / secs / 1000))
    }
}
