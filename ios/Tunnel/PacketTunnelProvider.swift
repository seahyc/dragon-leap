// The phone's tunnel. It does two jobs for as long as it runs:
//  1. carry a WireGuard tunnel when the plan (Shared/Plan.swift) says the current network should use it,
//     and park otherwise (the extension stays up but WireGuard is stopped and nothing is routed here);
//  2. keep one long-poll open to the control plane: push status, pull commands, apply them, answer.
//     How long each poll is held, and the WireGuard keepalive, come from Shared/Power.swift; what the
//     phone spends doing it is counted in Shared/Telemetry.swift and reported with the status.
// iOS starts this extension by connect-on-demand, so it runs on every network and the control channel
// never depends on the tunnel being up.
import Foundation
import NetworkExtension
import Network
import WireGuardKit
import os
import UIKit

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let log = Logger(subsystem: DL.tunnelBundleID, category: "tunnel")
    private let queue = DispatchQueue(label: "dragonleap.tunnel")
    private lazy var adapter = WireGuardAdapter(with: self) { [log] _, m in log.info("\(m, privacy: .public)") }

    private var settings = Settings()
    private var profile: Profile?
    private var profileRev = 0
    private var net: NetType = .none
    private var fingerprint = ""
    private var plan: Plan = .park(reason: "starting")
    private var running = false          // WireGuard adapter started
    private var parkedSettingsApplied = false
    private let monitor = NWPathMonitor()
    private var loop: Task<Void, Never>?
    private var poll: Task<SyncReply, Error>?
    private var stopped = false
    private var replanItem: DispatchWorkItem?
    private var meter = Meter()          // touched on `queue` only
    private var pokeItem: DispatchWorkItem?
    private var link = LinkWatch()       // touched on `queue` only

    // MARK: lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        loadShared()
        DispatchQueue.main.async { UIDevice.current.isBatteryMonitoringEnabled = true }
        monitor.pathUpdateHandler = { [weak self] path in self?.queue.async { self?.pathChanged(path) } }
        monitor.start(queue: queue)
        // The first path report decides the first plan; the tunnel counts as started once that plan is in.
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.net = Self.type(of: self.monitor.currentPath)
            self.fingerprint = Self.fingerprint(self.net)
            self.replan { completionHandler(nil) }
            self.startLoop()
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        stopped = true
        loop?.cancel(); poll?.cancel()
        monitor.cancel()
        queue.async {
            _ = self.meter.snapshot(battery: nil, charging: nil)
            if self.running { self.adapter.stop { _ in completionHandler() } } else { completionHandler() }
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        queue.async {
            switch messageData.first {
            case DL.msgReload:
                self.loadShared()
                self.replan { self.poke(); completionHandler?(Data("ok".utf8)) }   // settings may have changed power
            case DL.msgStatus:
                self.status { s in completionHandler?(try? JSONEncoder.snake.encode(s)) }
            default:
                completionHandler?(nil)
            }
        }
    }

    // MARK: shared state

    private func loadShared() {
        settings = Vault.getJSON("settings") ?? Settings()
        profile = Vault.getJSON("profile")
        profileRev = Int(String(data: Vault.get("profile-rev") ?? Data(), encoding: .utf8) ?? "") ?? 0
    }
    private func saveSettings() { Vault.setJSON("settings", settings) }

    // MARK: the network

    private static func type(of path: Network.NWPath) -> NetType {
        guard path.status == .satisfied else { return .none }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        return .wifi   // wired or other: treated like a LAN
    }

    /// IPv4 networks the phone is directly on (not the tunnel, not loopback), as CIDR strings.
    static func localPrefixes() -> [String] {
        var out: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return out }
        defer { freeifaddrs(head) }
        var p = head
        while let i = p {
            defer { p = i.pointee.ifa_next }
            let name = String(cString: i.pointee.ifa_name)
            guard let sa = i.pointee.ifa_addr, let mask = i.pointee.ifa_netmask, sa.pointee.sa_family == UInt8(AF_INET),
                  (i.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  !name.hasPrefix("utun"), !name.hasPrefix("lo"), !name.hasPrefix("ipsec") else { continue }
            var a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.nonzeroBitCount }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &a, &text, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let ip = String(cString: text)
            if ip.hasPrefix("169.254.") { continue }
            out.append("\(ip)/\(bits)")
        }
        return out
    }

    private static func fingerprint(_ n: NetType) -> String { n.rawValue + "|" + localPrefixes().sorted().joined(separator: ",") }

    private func pathChanged(_ path: Network.NWPath) {
        let n = Self.type(of: path)
        let fp = Self.fingerprint(n)
        guard n != net || fp != fingerprint else { return }
        log.info("network is now \(n.rawValue, privacy: .public)")
        if fp != fingerprint, settings.hold { settings.hold = false; saveSettings() }   // `up` lasts until the network changes
        net = n; fingerprint = fp
        replanItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.replan { self?.poke() } }
        replanItem = item
        queue.asyncAfter(deadline: .now() + 0.6, execute: item)
    }

    // MARK: planning and acting

    private func replan(_ done: (() -> Void)? = nil) {
        let routes = profile?.splitRoutes ?? []
        let new = Planner.decide(settings, net: net, local: Self.localPrefixes(), splitRoutes: routes, hasProfile: profile != nil)
        log.info("plan: \(String(describing: new), privacy: .public)")
        act(new) { [weak self] in
            guard let self else { return }
            self.plan = new
            self.meter.mark(net: self.net, carrying: !new.isParked)
            done?()
        }
    }

    private func act(_ new: Plan, _ done: @escaping () -> Void) {
        switch new {
        case .park:
            let stop: (@escaping () -> Void) -> Void = { next in
                if self.running { self.adapter.stop { _ in self.queue.async { self.running = false; self.parkedSettingsApplied = false; self.meter.tunnelStopped(); self.link = LinkWatch(); next() } } } else { next() }
            }
            stop {
                guard !self.parkedSettingsApplied else { return done() }
                self.setParked { done() }
            }
        case .tunnel(let mode, let routes):
            guard let profile, let exitName = settings.exit ?? profile.exit ?? profile.exits.keys.sorted().first, let exit = profile.exits[exitName] else {
                return act(.park(reason: "the profile has no exit"), done)
            }
            let ka = Power.keepalive(settings, net: net)
            let text = WgText.make(exit: exit, mode: mode, routes: routes, keepalive: ka)
            guard let config = try? TunnelConfiguration(fromWgQuickConfig: text, called: "dragonleap") else {
                log.error("profile did not make a valid WireGuard configuration")
                return act(.park(reason: "the profile is not valid"), done)
            }
            if running {
                adapter.update(tunnelConfiguration: config) { [log] e in
                    if let e { log.error("update failed: \(String(describing: e), privacy: .public)") }
                    done()
                }
            } else {
                adapter.start(tunnelConfiguration: config) { [log] e in
                    if let e { log.error("start failed: \(String(describing: e), privacy: .public)") } else { self.running = true; self.parkedSettingsApplied = false }
                    done()
                }
            }
        }
    }

    /// A tunnel that routes nothing: the extension stays alive, the phone's traffic is untouched.
    private func setParked(_ done: @escaping () -> Void) {
        let s = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "192.0.2.1")
        let v4 = NEIPv4Settings(addresses: ["192.0.2.2"], subnetMasks: ["255.255.255.255"])
        v4.includedRoutes = []
        s.ipv4Settings = v4
        setTunnelNetworkSettings(s) { [log] e in
            if let e { log.error("parking failed: \(e.localizedDescription, privacy: .public)") } else { self.parkedSettingsApplied = true }
            done()
        }
    }

    // MARK: status

    /// The battery as UIKit reports it. Read on the main thread, used from `queue`.
    private var battery: (level: Double?, state: String?) = (nil, nil)
    private func readBattery(_ then: @escaping () -> Void) {
        DispatchQueue.main.async {
            let d = UIDevice.current
            let level = d.batteryLevel >= 0 ? Double(d.batteryLevel) : nil
            let state: String? = [.unplugged: "unplugged", .charging: "charging", .full: "full"][d.batteryState]
            self.queue.async { self.battery = (level, state); then() }
        }
    }

    private func status(_ done: @escaping (Status) -> Void) {
        func make(hs: Int?, rx: Int?, tx: Int?) -> Status {
            var routes: [String] = [], state = "parked", reason: String?
            switch plan {
            case .park(let r): reason = r
            case .tunnel(_, let rs): routes = rs; state = running ? link.state(handshakeAge: hs, rx: rx ?? 0, tx: tx ?? 0) : "connecting"
            }
            let exit = settings.exit ?? profile?.exit
            return Status(state: state, engaged: !plan.isParked, mode: settings.mode, exit: exit, network: net.rawValue, parkReason: reason, routes: routes,
                          enabled: settings.enabled, onDemand: ["cellular": settings.cellular, "wifi": settings.wifi], hold: settings.hold,
                          handshakeAgeS: hs, rxBytes: rx, txBytes: tx, profileRev: profileRev,
                          app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?", updated: Int(Date().timeIntervalSince1970),
                          power: settings.power, telemetry: settings.telemetry ? meter.snapshot(battery: battery.level, charging: battery.state) : nil)
        }
        guard running else { let s = make(hs: nil, rx: nil, tx: nil); Vault.setJSON("status", s); return done(s) }
        adapter.getRuntimeConfiguration { text in self.queue.async {
            var hs: Int?, rx: Int?, tx: Int?
            for line in (text ?? "").split(separator: "\n") {
                let kv = line.split(separator: "=", maxSplits: 1).map(String.init)
                guard kv.count == 2 else { continue }
                switch kv[0] {
                case "last_handshake_time_sec": if let t = Int(kv[1]), t > 0 { hs = Int(Date().timeIntervalSince1970) - t }
                case "rx_bytes": rx = Int(kv[1])
                case "tx_bytes": tx = Int(kv[1])
                default: break
                }
            }
            if let rx, let tx { self.meter.tunnel(rx: rx, tx: tx) }
            let s = make(hs: hs, rx: rx, tx: tx)
            Vault.setJSON("status", s)
            done(s)
        } }
    }

    private func statusAsync() async -> Status {
        await withCheckedContinuation { c in readBattery { self.status { c.resume(returning: $0) } } }
    }

    // MARK: the control channel

    /// Wake the long-poll so a changed status goes out soon. Changes that come close together (a network
    /// change, then the replan, then the handshake) go out as one send.
    private func poke() {
        queue.async {
            guard self.pokeItem == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pokeItem = nil
                self.meter.t.pokes += 1
                self.poll?.cancel()
            }
            self.pokeItem = item
            self.queue.asyncAfter(deadline: .now() + Power.coalesce, execute: item)
        }
    }

    private func onQueue<T>(_ f: @escaping () -> T) async -> T { await withCheckedContinuation { c in queue.async { c.resume(returning: f()) } } }

    private func startLoop() {
        loop = Task { [weak self] in
            var failures = 0
            while let self, !Task.isCancelled, !self.stopped {
                guard let cfg: ControlConfig = Vault.getJSON("control"), let key = try? DeviceKey() else {
                    try? await Task.sleep(nanoseconds: 5_000_000_000); self.queue.async { self.loadShared() }; continue
                }
                let client = ControlClient(config: cfg, key: key)
                let status = await self.statusAsync()
                let (rev, wait) = await self.onQueue { (self.profileRev, Power.pollWait(self.settings, net: self.net)) }
                let task = Task { try await client.sync(status: status, profileRev: rev, wait: wait) }
                self.poll = task
                defer { let b = client.bytes; self.queue.async { self.meter.t.polls += 1; self.meter.t.controlBytes += b } }
                do {
                    let reply = try await task.value
                    failures = 0
                    if reply.profile != nil || !reply.commands.isEmpty { self.queue.async { self.meter.t.wakes += 1 } }
                    if let p = reply.profile { self.adopt(p, rev: reply.profileRev) }
                    for c in reply.commands { await self.handle(c, client) }
                } catch is CancellationError {
                    // poked: go round again with fresh status
                } catch let e as URLError where e.code == .cancelled {
                } catch {
                    failures += 1
                    self.queue.async { self.meter.t.failures += 1 }
                    self.log.error("control plane: \(error.localizedDescription, privacy: .public)")
                    try? await Task.sleep(nanoseconds: UInt64(min(60, 2 << min(failures, 5))) * 1_000_000_000)
                }
            }
        }
    }

    private func adopt(_ p: Profile, rev: Int) {
        queue.async {
            self.profile = p; self.profileRev = rev
            Vault.setJSON("profile", p); Vault.set("profile-rev", Data(String(rev).utf8))
            self.replan()
        }
    }

    private func handle(_ c: Command, _ client: ControlClient) async {
        log.info("command \(c.op, privacy: .public) from \(c.by, privacy: .public)")
        let outcome: (ok: Bool, result: [String: Any]) = await withCheckedContinuation { cont in
            queue.async {
                var s = self.settings
                let r = Commands.apply(c.op, c.args, to: &s, profile: self.profile)
                guard r.ok else { return cont.resume(returning: r) }
                self.settings = s; self.saveSettings()
                self.replan { cont.resume(returning: r) }
            }
        }
        // `up` and `mode` start a handshake: give it a few seconds so the answer says whether it worked.
        if outcome.ok, !plan.isParked { for _ in 0..<12 { if await statusAsync().state == "up" { break }; try? await Task.sleep(nanoseconds: 700_000_000) } }
        do { try await client.ack(c.id, ok: outcome.ok, result: outcome.result, status: await statusAsync()) }
        catch { log.error("ack failed: \(error.localizedDescription, privacy: .public)") }
    }
}
