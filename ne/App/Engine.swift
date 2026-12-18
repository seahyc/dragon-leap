// The app's whole model: a list of exits (one NETunnelProviderManager each) and the user's choice.
//
// Rules:
// - The user's choice, an exit name or "none", is the only input. It is written only by `choose`.
// - `apply` makes the tunnels match it: exactly the chosen exit running, or none. It never picks an
//   exit by itself and never turns one on when the choice is "none".
// - Status is reported, never acted on: no failover, no switching.
import Foundation
import Network
import NetworkExtension
import WireGuardKit

enum EngineError: LocalizedError {
    case via(String)
    var errorDescription: String? {
        switch self {
        case .via(let why): return "套层出口没设好：\(why)"
        }
    }
}

final class Engine {
    /// ~/Library/Group Containers/93MG78A4J4.com.seahyc.dragonleap/status.json.
    static var statusURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: DragonLeap.appGroup)?
            .appendingPathComponent("status.json")
    }

    /// A copy of the status outside the group container, which macOS hides from Terminal (and so from
    /// dragonctl and the MCP server). Same fields, plus which configurations are exits and which is the site.
    static let publicStatusURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/DragonLeap/app-status.json")

    private let defaults = UserDefaults(suiteName: DragonLeap.appGroup) ?? .standard
    private let pathMonitor = NWPathMonitor()
    private var online = true
    private(set) var managers: [NETunnelProviderManager] = []
    private(set) var health = "unknown"   // working | connecting | trouble | offline | unknown
    private(set) var detail = ""
    var onChange: (() -> Void)?

    var choice: String { defaults.string(forKey: "exit") ?? "none" }
    func role(_ m: NETunnelProviderManager) -> String {
        ((m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[DragonLeap.roleKey] as? String) ?? "exit"
    }
    /// Exits carry the internet; the menu lists only these.
    var exits: [String] { managers.filter { role($0) == "exit" }.compactMap(\.localizedDescription) }
    /// The home link: a site tunnel (home network only) that runs while the choice is Off, so the
    /// home machines can still reach this Mac. One app runs one tunnel, so it yields to any exit.
    var site: String? { managers.first { role($0) == "site" }?.localizedDescription }
    var keepHomeLink: Bool {
        get { defaults.object(forKey: "keepHomeLink") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "keepHomeLink"); apply() }
    }
    /// What should be running: the chosen exit, else the home link (if kept and not already on the
    /// home network), else nothing.
    var target: String? { choice != "none" ? choice : (keepHomeLink && !atHome ? site : nil) }
    /// On the home network itself (Wi-Fi with an address inside the home link's routes): the home
    /// link would only get in the way.
    var atHome: Bool {
        guard homeRoutes.contains(where: { r in Self.localIPv4().contains { Self.contains(r, $0) } }) else { return false }
        // Other networks use the same numbers (an office with a 192.168.1.x LAN): when the home gateway is
        // known, only that gateway makes this home.
        guard let gateway = homeGateway else { return true }
        return Self.normMAC(PacketSize.network()) == Self.normMAC(gateway)
    }
    /// What home detection is using, for `dragonctl status` and doctor: the stored home gateway, the gateway of this
    /// network, and the verdict. `dragonleap://home?gateway=here` also logs it.
    func homeReport() -> [String: Any] {
        ["gateway": homeGateway ?? NSNull(), "network": PacketSize.network() ?? NSNull(), "at_home": atHome]
    }
    /// arp prints hardware addresses without leading zeros (0:a:b:...); the router console pads them.
    static func normMAC(_ s: String?) -> String? {
        guard let s else { return nil }
        let o = s.lowercased().split(separator: ":")
        return o.count == 6 ? o.map { String(Int($0, radix: 16) ?? 0, radix: 16) }.joined(separator: ":") : s.lowercased()
    }
    /// The home link's IPv4 routes.
    private var homeRoutes: [IPAddressRange] {
        guard let site, let m = manager(site), let text = siteFullText(m),
              let config = try? TunnelConfiguration(fromWgQuickConfig: text, called: site) else { return [] }
        return config.peers.flatMap(\.allowedIPs).filter { $0.address is IPv4Address }
    }
    /// The home link's own text, with every home route. `wgQuickConfig` (what the tunnel reads) holds the
    /// same minus the routes the current network owns, so the extension needs no change for it.
    private static let fullKey = "wgQuickFull"
    private func siteFullText(_ m: NETunnelProviderManager) -> String? {
        ((m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[Self.fullKey] as? String) ?? wgQuick(m)
    }
    /// Write the text the tunnel will read: the full home routes minus those this network owns. False when
    /// nothing is left to carry.
    private func carrySite(_ m: NETunnelProviderManager) -> Bool {
        guard let proto = m.protocolConfiguration as? NETunnelProviderProtocol, var pc = proto.providerConfiguration,
              let full = siteFullText(m), let config = try? TunnelConfiguration(fromWgQuickConfig: full, called: m.localizedDescription) else { return true }
        let local = Self.localIPv4().map { "\($0)/32" }
        let clash = Chain.colliding(routes: config.peers.flatMap(\.allowedIPs).map(\.stringRepresentation), local: local)
        let peers = config.peers.map { p -> PeerConfiguration in var p = p; p.allowedIPs = p.allowedIPs.filter { !clash.contains($0.stringRepresentation) }; return p }
        guard peers.contains(where: { !$0.allowedIPs.isEmpty }) else { Self.log("home link: every home route is on this network; not starting"); return false }
        if !clash.isEmpty { Self.log("home link: leaving out \(clash.joined(separator: ", ")), which this network owns") }
        pc[Self.fullKey] = full
        pc[DragonLeap.wgQuickKey] = TunnelConfiguration(name: config.name, interface: config.interface, peers: peers).asWgQuickConfig()
        proto.providerConfiguration = pc
        return true
    }
    /// The home network's gateway (its hardware address, as PacketSize.network() reports it). Set with
    /// dragonleap://home?gateway=...; without it any network that shares an address counts as home.
    var homeGateway: String? {
        get { defaults.string(forKey: "homeGateway") }
        set { defaults.set(newValue, forKey: "homeGateway") }
    }
    /// Home-link routes this network owns, which the tunnel leaves out (see the tunnel's startTunnel).
    func collidingHomeRoutes() -> [String] {
        let local = Self.localIPv4().map { "\($0)/32" }
        return Chain.colliding(routes: homeRoutes.map(\.stringRepresentation), local: local).sorted()
    }
    private var siteCollisions: [String] = []
    /// The home link is up with a route set that no longer fits this network: stop it, and the next apply
    /// starts it again with the right one.
    func restartSiteIfRoutesChanged() {
        guard choice == "none", let site, let m = manager(site), [.connected, .connecting].contains(m.connection.status),
              collidingHomeRoutes() != siteCollisions else { return }
        Self.log("home link: this network changed which home routes it owns; restarting the link")
        m.connection.stopVPNTunnel()
    }
    private(set) var latencyMs: Int?
    /// Round trip from this Mac to each exit's front door (its endpoint), over the physical network
    /// and outside any tunnel. Tells a slow road (the local network, the border) from a slow exit,
    /// and compares exits without switching.
    private(set) var pathMs: [String: Int] = [:]
    private var pathsMeasured = Date.distantPast
    func lastWorked(_ name: String) -> Date? {
        (defaults.object(forKey: "lastWorked.\(name)") as? Double).map(Date.init(timeIntervalSince1970:))
    }
    var active: String {
        managers.first { role($0) == "exit" && $0.connection.status == .connected }?.localizedDescription ?? "none"
    }

    init() {
        // The app may start with a tunnel already up (an update, a restart): learn the network now, so the
        // numbers measured on it show at once instead of after the next check.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let net = PacketSize.network()
            DispatchQueue.main.async {
                guard let self, self.packetNetwork == nil, let net else { return }
                self.packetNetwork = net; self.writeStatus(exit: self.choice); self.onChange?()
            }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                self.online = path.status == .satisfied
                self.networkMoved()
                // Moving on or off the home network starts or stops the home link.
                if self.choice == "none" { self.restartSiteIfRoutesChanged(); self.apply() } else { self.refresh(); self.checkCountry() }
            }
        }
        pathMonitor.start(queue: .global())
        NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
    }

    func manager(_ name: String) -> NETunnelProviderManager? {
        managers.first { $0.localizedDescription == name }
    }

    func load(_ done: @escaping () -> Void = {}) {
        NETunnelProviderManager.loadAllFromPreferences { list, _ in
            DispatchQueue.main.async {
                self.managers = (list ?? [])
                    .filter { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == DragonLeap.tunnelBundleID }
                    .sorted { ($0.localizedDescription ?? "") < ($1.localizedDescription ?? "") }
                done()
            }
        }
    }

    // MARK: a tunnel inside a tunnel

    /// The key for this exit's loss and upload: the exit plus what it goes through.
    func routeKey(_ exit: String) -> String { PacketPolicy.routeKey(exit: exit, via: via(exit)) }

    /// Which exit each exit goes through ("de-home" -> "de-office"); absent = straight to it.
    var vias: [String: String] { defaults.dictionary(forKey: "via") as? [String: String] ?? [:] }
    func via(_ exit: String) -> String? { vias[exit] }

    /// Set (or with nil, clear) what `exit` goes through, and reconnect it if it is running.
    func setVia(_ exit: String, through: String?) -> String? {
        var all = vias
        if let through {
            if let why = Chain.refusal(exit: exit, through: through, exits: exits, vias: all) { return why }
            all[exit] = through
        } else {
            all[exit] = nil
        }
        guard all != vias else { return nil }
        defaults.set(all, forKey: "via")
        Self.log("\(exit): now goes \(through.map { "through \($0)" } ?? "straight")")
        if choice == exit { restartExit() } else { refresh() }
        return nil
    }

    // MARK: exit, road and layer (ne/App/Selection.swift)

    /// The three choices the panel shows, read from what runs.
    var selection: Selection { Routes.decompose(choice: choice, vias: vias, exits: exits) }
    var destinations: [String] { Routes.destinations(exits) }
    func roads(_ exit: String) -> [String] { Routes.roads(exit, exits: exits) }
    /// The road last used with each exit, so going back to home goes back by the road it used.
    var rememberedRoads: [String: String] { defaults.dictionary(forKey: "road") as? [String: String] ?? [:] }

    /// What is known about one road to one exit on this network: the round trip through the tunnel and loss
    /// from the last time it ran (kept per exit and road), else the time to the road's first hop.
    struct RoadMeasure {
        var ms: Int?             // round trip
        var endToEnd = false     // ms is through the tunnel (true) or only to the front door (false)
        var loss: Int?
        var upload: Int?
        var download: Int?
        var lossBig: Double?     // loss of full-size packets
        var lossBySize: [String: Double]?
        var shape: PacketPolicy.LossShape?
        var ceiling: Int?        // KB/s one TCP stream can reach, from round trip and loss
        var measured: Double?
        var block: Block?
    }
    /// `layer`: whether a road is usable depends on the layer on top (default: the one chosen now);
    /// the road's numbers are its own, without a layer.
    func measure(exit: String, road: String, layer: String?? = .none) -> RoadMeasure {
        var m = RoadMeasure()
        m.block = Routes.block(exit: exit, road: road, layer: layer ?? selection.layer, exits: exits)
        fill(&m, key: Routes.qualityKey(exit: exit, road: road, exits: exits))
        if m.ms == nil {
            m.ms = Routes.carrier(road).flatMap { pathMs[$0] } ?? pathMs[Routes.manager(exit: exit, road: road, exits: exits)]
        }
        return m
    }

    /// A layer on top of this exit and road: why not (if so), and what it measured the last time it ran
    /// there (kept per exit, road and layer), else the time to the layer's own front door.
    func measure(layer: String, exit: String?, road: String) -> RoadMeasure {
        var m = RoadMeasure()
        m.block = Routes.block(layer: layer, exit: exit, road: road, exits: exits)
        if let exit { fill(&m, key: Routes.qualityKey(exit: exit, road: road, layer: layer, exits: exits)) }
        if m.ms == nil { m.ms = pathMs[layer] }
        return m
    }

    private func fill(_ m: inout RoadMeasure, key: String) {
        guard let q = packets.quality(exit: key, network: packetNetwork) else { return }
        m.loss = q.lossPct; m.upload = q.uploadKBps; m.download = q.downloadKBps; m.measured = q.measured
        if let r = q.rttMs { m.ms = r; m.endToEnd = true }
        m.lossBig = q.lossBigPct; m.lossBySize = q.lossBySize
        if let by = q.lossBySize {
            m.shape = PacketPolicy.lossShape(Dictionary(uniqueKeysWithValues: by.compactMap { k, v in Int(k).map { ($0, v) } }))
        }
        if let r = q.rttMs, let big = q.lossBigPct ?? Optional(Double(q.lossPct)) {
            m.ceiling = PacketPolicy.streamCeilingKBps(mtu: packets.mtu(exit: key, network: packetNetwork) ?? 1396, rttMs: r, lossPct: big)
        }
    }

    /// Apply three choices: one configuration to run, and the carrying table it needs (a tunnel road, or
    /// WARP inside the exit). The table is rebuilt from the choice, so an old entry can't block a new one.
    /// Reconnects once.
    func select(_ sel: Selection, completion: @escaping (Error?) -> Void) {
        guard let plan = Routes.compose(sel, exits: exits) else {
            let why: String
            switch Routes.block(layer: sel.layer, exit: sel.exit, road: sel.road, exits: exits) {
            case .noSuchLayer?: why = "no layer \(sel.layer ?? "") is set up (dragonctl layers)"
            case .layerOnTunnel?: why = "a layer can't ride a tunnel road (three tunnels deep); pick a straight or relay road, or set the layer off"
            default: why = "no road \(sel.road) to \(sel.exit ?? "none")"
            }
            return completion(EngineError.via(why))
        }
        for (inner, carrier) in plan.vias {
            var others = plan.vias; others[inner] = nil
            if let why = Chain.refusal(exit: inner, through: carrier, exits: exits, vias: others) { return completion(EngineError.via(why)) }
        }
        if let exit = sel.exit {
            var r = rememberedRoads; r[exit] = sel.road; defaults.set(r, forKey: "road")
        }
        let viasChanged = plan.vias != vias
        if viasChanged {
            defaults.set(plan.vias, forKey: "via")
            Self.log("carrying now: \(plan.vias.isEmpty ? "none" : plan.vias.map { "\($0.key) through \($0.value)" }.sorted().joined(separator: ", "))")
        }
        guard choice != plan.choice else {
            if viasChanged { restartExit() } else { refresh() }
            return completion(nil)
        }
        choose(plan.choice == "none" ? nil : plan.choice, completion: completion)
    }

    // MARK: choice

    /// The user picked an exit, or nil for Off. Save the choice first, then apply it.
    func choose(_ name: String?, completion: @escaping (Error?) -> Void) {
        defaults.set(name ?? "none", forKey: "exit")
        apply(completion)
    }

    /// Make the tunnels match the choice. Safe to call any time (launch, timer): it only ever starts the chosen exit.
    func apply(_ completion: @escaping (Error?) -> Void = { _ in }) {
        let want = target ?? "none"
        let stopping = managers.filter { $0.localizedDescription != want && ![.disconnected, .invalid].contains($0.connection.status) }
        stopping.forEach { $0.connection.stopVPNTunnel() }
        guard want != "none", let m = manager(want) else {
            refresh(); completion(nil); return
        }
        // One tunnel at a time: wait for the old one to finish stopping before starting the next.
        if !stopping.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.apply(completion) }
            return
        }
        if [.connected, .connecting, .reasserting].contains(m.connection.status) {
            if restarting { Self.log("\(want): already \(m.connection.status.rawValue) when reconnecting; settings not re-applied") }
            refresh(); completion(nil); return
        }
        restarting = false
        // Never run bare an exit that should be wrapped.
        if let outer = via(want), manager(outer).flatMap(wgQuick) == nil {
            refresh()
            return completion(EngineError.via("\(outer) is not set up"))
        }
        ensureDNS(m)
        guard role(m) == "exit" else {
            siteCollisions = collidingHomeRoutes()
            guard carrySite(m) else { refresh(); return completion(nil) }
            return start(m, completion)
        }
        // Work out the local country's routes off the main thread (a network call, or the cache).
        let wantLocal = localStaysLocal
        let rules = directRules
        DispatchQueue.global(qos: .userInitiated).async {
            var cc: String?, skip: [String] = []
            if wantLocal, let ifname = Self.physicalInterface(), let c = LocalDirect.country(interface: ifname),
               let local = LocalDirect.prefixes(c) {
                cc = c; skip = local
            }
            skip += rules()   // the route rules the user approved (Advisor)
            let net = PacketSize.network()
            let v6 = Self.physicalInterface().map(EndpointFamily.hasGlobalIPv6) ?? false
            Self.log("network \(net ?? "unknown") for \(want)\(v6 ? ", IPv6 available" : "")")
            DispatchQueue.main.async {
                self.packetNetwork = net
                self.setCarried(m, skip, mtu: self.packets.mtu(exit: want, network: net), ipv6: v6, network: net)
                self.localCountry = cc
                self.start(m, completion)
            }
        }
    }

    /// Local traffic stays local: everything except the country this Mac is in goes through the exit.
    var localStaysLocal: Bool {
        get { defaults.object(forKey: "localStaysLocal") as? Bool ?? true }   // needs tunnel build 2 (excludedRoutes)
        set {
            defaults.set(newValue, forKey: "localStaysLocal")
            restartExit()
        }
    }
    /// IPv4 prefixes the user's route rules send direct (blocking; called off the main thread).
    var directRules: () -> [String] = { [] }
    /// The country whose traffic currently skips the exit, if any.
    private(set) var localCountry: String?

    /// Reconnect the running exit so new routes apply (a one-to-two-second gap). Used only when the
    /// user flips the setting or the Mac moves to another country, never to change the exit.
    private var restarting = false
    func restartExit() {
        guard choice != "none", let m = manager(choice), m.connection.status != .disconnected else { return apply() }
        Self.log("\(choice): reconnecting to apply new settings")
        restarting = true
        m.connection.stopVPNTunnel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.apply() }
    }

    /// The exit's peer always carries everything (0.0.0.0/0, ::/0); `skip` (IPv4 prefixes) is handed
    /// to the tunnel extension as excluded routes, so those addresses leave through the local network.
    /// (Carving them out of AllowedIPs instead left the system routing them into the tunnel, where
    /// WireGuard dropped them.)
    /// `mtu`: the packet size measured for this exit on this network (PacketSize), or nil for
    /// WireGuardKit's default (1280). Applied to every exit unless its size is explicitly pinned.
    private func setCarried(_ m: NETunnelProviderManager, _ skip: [String], mtu: Int?, ipv6: Bool = false, network: String? = nil) {
        guard let proto = m.protocolConfiguration as? NETunnelProviderProtocol, var pc = proto.providerConfiguration,
              let text = pc[DragonLeap.wgQuickKey] as? String,
              let config = try? TunnelConfiguration(fromWgQuickConfig: text, called: m.localizedDescription) else { return }
        let all = ["0.0.0.0/0", "::/0"].compactMap(IPAddressRange.init(from:))
        // Front door: the IPv6 endpoint when this network has IPv6 and it hasn't failed here lately,
        // else the file's own (IPv4) endpoint, remembered the first time it is replaced.
        let name = m.localizedDescription ?? "?"
        if pc[Self.endpoint4Key] == nil, config.peers.count == 1, let e = config.peers[0].endpoint {
            pc[Self.endpoint4Key] = e.stringRepresentation
        }
        var front: Endpoint?
        if let e6 = pc[Self.endpoint6Key] as? String, config.peers.count == 1 {
            let six = EndpointFamily.useIPv6(endpoint6: e6, hasGlobalIPv6: ipv6, failedAt: ipv6FailedAt(name, network),
                                             now: Date().timeIntervalSince1970)
            front = six ? Endpoint(from: e6) : (pc[Self.endpoint4Key] as? String).flatMap(Endpoint.init(from:))
            family[name] = six && front != nil ? "IPv6" : "IPv4"
            Self.log("\(name) front door \(front?.stringRepresentation ?? "?") (\(family[name]!))")
        } else {
            family[name] = nil
        }
        let peers = config.peers.map { p -> PeerConfiguration in
            var p = p; p.allowedIPs = all
            if let front { p.endpoint = front }
            return p
        }
        var iface = config.interface
        // Always measured. An `MTU =` in an exit's
        // file is only a starting value; copies, imports and old files used to freeze a size that
        // was right for some other road. Only an explicit pin (providerConfiguration mtuPinned) keeps it.
        let manual = iface.mtu != nil && pc[Self.mtuPinnedKey] != nil
        Self.log("\(m.localizedDescription ?? "?") packet size \(mtu.map(String.init) ?? "default")\(manual ? " (pinned, kept)" : "")")
        if !manual {
            iface.mtu = mtu.map { UInt16($0) }
            pc[Self.mtuAutoKey] = mtu == nil ? nil : true
        }
        pc[DragonLeap.wgQuickKey] = TunnelConfiguration(name: config.name, interface: iface, peers: peers).asWgQuickConfig()
        pc[DragonLeap.excludeV4Key] = skip.isEmpty ? nil : skip
        pc[DragonLeap.viaKey] = m.localizedDescription.flatMap { via($0) }.flatMap { outerText($0) }
        proto.providerConfiguration = pc
    }

    static let mtuAutoKey = "mtuAuto"
    /// An exit's IPv6 front door ("host:port"), from its file's `# Endpoint6 =` line or dragonctl.
    static let endpoint6Key = "endpoint6"
    /// The file's own endpoint, kept so IPv4 can be restored after the IPv6 one was used.
    static let endpoint4Key = "endpoint4"
    /// Which family each exit is using now ("IPv4"/"IPv6"); only for exits with an IPv6 endpoint.
    private(set) var family: [String: String] = [:]

    private func ipv6FailedAt(_ exit: String, _ network: String?) -> Double? {
        (defaults.dictionary(forKey: "ipv6Failed")?["\(exit)|\(network ?? "?")"] as? Double)
    }
    private func noteIPv6Failed(_ exit: String) {
        var d = defaults.dictionary(forKey: "ipv6Failed") ?? [:]
        let now = Date().timeIntervalSince1970
        d = d.filter { (($0.value as? Double) ?? 0) > now - EndpointFamily.failureMemory }
        d["\(exit)|\(packetNetwork ?? "?")"] = now
        defaults.set(d, forKey: "ipv6Failed")
    }

    /// Give an exit an IPv6 front door (or remove it with nil). Takes effect at its next connect.
    func setEndpoint6(exit: String, endpoint: String?, completion: @escaping (Error?) -> Void) {
        guard let m = manager(exit), let proto = m.protocolConfiguration as? NETunnelProviderProtocol,
              var pc = proto.providerConfiguration else {
            return completion(NSError(domain: "DragonLeap", code: 4, userInfo: [NSLocalizedDescriptionKey: "No exit named \(exit)"]))
        }
        if let endpoint, Endpoint(from: endpoint) == nil {
            return completion(NSError(domain: "DragonLeap", code: 5, userInfo: [NSLocalizedDescriptionKey: "Not an endpoint: \(endpoint) (host:port, [v6]:port)"]))
        }
        pc[Self.endpoint6Key] = endpoint
        proto.providerConfiguration = pc
        m.protocolConfiguration = proto
        m.saveToPreferences { error in DispatchQueue.main.async { completion(error) } }
    }
    /// Set only by an explicit "keep this size" request; nothing sets it from a file.
    static let mtuPinnedKey = "mtuPinned"

    /// The outer exit's file, with the packet size measured for it on this network.
    private func outerText(_ name: String) -> String? {
        guard let text = manager(name).flatMap(wgQuick),
              let config = try? TunnelConfiguration(fromWgQuickConfig: text, called: name) else { return nil }
        var iface = config.interface
        iface.mtu = UInt16(packets.mtu(exit: name, network: packetNetwork) ?? Chain.outerMTU)
        return TunnelConfiguration(name: name, interface: iface, peers: config.peers).asWgQuickConfig()
    }

    /// ~/Library/Logs/DragonLeap/engine.log: what the engine applied and why, one line each.
    static func log(_ line: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DragonLeap/engine.log")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let text = "\(f.string(from: Date())) \(line)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
        else { try? Data(text.utf8).write(to: url) }
    }
    let packets = PacketSize()
    private(set) var packetNetwork: String?
    /// The packet size was too big and the exit reconnected with a smaller one: tell the user.
    var onShrink: ((String, Int, Int) -> Void)?
    /// The tunnel was quiet and reconnected with a bigger packet size.
    var onGrow: ((String, Int, Int) -> Void)?

    /// The tunnel's packet size as configured now.
    func mtu(_ m: NETunnelProviderManager) -> Int {
        guard let text = wgQuick(m), let c = try? TunnelConfiguration(fromWgQuickConfig: text, called: m.localizedDescription),
              let v = c.interface.mtu else { return PacketSize.floor }
        return Int(v)
    }

    /// Is the exit's packet size explicitly pinned? Then the app leaves it alone.
    func manualMTU(_ m: NETunnelProviderManager) -> Bool {
        guard let proto = m.protocolConfiguration as? NETunnelProviderProtocol, let pc = proto.providerConfiguration,
              let text = pc[DragonLeap.wgQuickKey] as? String,
              let c = try? TunnelConfiguration(fromWgQuickConfig: text, called: m.localizedDescription) else { return false }
        return c.interface.mtu != nil && pc[Self.mtuPinnedKey] != nil
    }

    private var fullAt: [String: Double] = [:]      // exit -> last full measurement (this connection or earlier)
    private var checkAt: [String: Double] = [:]     // exit -> last light check
    private var grewAt: [String: Double] = [:]      // exit -> last reconnect to use a bigger size
    private var traffic: [(t: Double, bytes: Int)] = []   // tunnel bytes (rx + tx), sampled every ~20 s
    /// The Mac's network changed (Wi-Fi, cable, hotspot): check the packet size at the next tick.
    /// (Path updates also come with the tunnel's own changes: at most one early check per two minutes.)
    func networkMoved() {
        let now = Date().timeIntervalSince1970
        for (k, v) in checkAt where now - v > 120 { checkAt[k] = 0 }
    }

    private func noteTraffic(_ bytes: Int) {
        guard bytes > 0 else { return }    // no answer from the extension: not a reading
        let now = Date().timeIntervalSince1970
        if let last = traffic.last, bytes < last.bytes { traffic = [] }   // a new connection resets the counters
        traffic.append((now, bytes))
        traffic.removeAll { now - $0.t > 150 }
    }
    /// Can the app restart for an update without cutting anything? The exit is off, or quiet.
    var quietForUpdate: Bool { choice == "none" || active == "none" || tunnelQuiet }
    /// Has the tunnel been quiet (keepalives, background sync) for the last minute or more?
    private var tunnelQuiet: Bool {
        guard let last = traffic.last, let first = traffic.first(where: { last.t - $0.t >= 60 }) else { return false }
        return PacketPolicy.quiet(bytes: last.bytes - first.bytes, seconds: last.t - first.t)
    }

    /// Every tick while the exit works: measure when PacketPolicy says so, shrink at once if the size
    /// is too big, and use a bigger size only when the tunnel is quiet (PacketPolicy.growNow).
    private func probePackets(_ m: NETunnelProviderManager, _ name: String) {
        // Wrapped in another tunnel: its size follows from the outer one, so measure only loss and upload.
        let wrapped = via(name) != nil
        guard let since = m.connection.connectedDate?.timeIntervalSince1970 else { return }
        let now = Date().timeIntervalSince1970
        let current = mtu(m)
        let manual = manualMTU(m)
        let metered = PacketPolicy.metered(gateway: Self.physicalInterface().flatMap(Advisor.gateway))
        // a bigger size was measured earlier: reconnect for it once the tunnel is quiet
        if !wrapped, !manual, now - (grewAt[name] ?? 0) > 1800,
           PacketPolicy.growNow(current: current, target: packets.mtu(exit: name, network: packetNetwork),
                                connectedFor: now - since, quiet: tunnelQuiet) {
            let target = packets.mtu(exit: name, network: packetNetwork) ?? current
            grewAt[name] = now
            Self.log("\(name): quiet for a minute, reconnecting to use packet size \(target) (was \(current))")
            onGrow?(name, current, target)
            return restartExit()
        }
        let due = PacketPolicy.due(now: now, connectedAt: since, lastFull: fullAt[name], lastCheck: checkAt[name],
                                   networkChanged: false, metered: metered)
        guard due != .none, !manual || due == .full else { return }
        checkAt[name] = now
        let route = routeKey(name)
        packets.measure(exit: name, route: route, sizes: !wrapped, current: current, endpoint: endpointHost(m), light: due == .light,
                        knownNetwork: packetNetwork,
                        still: { [weak self, weak m] in
                            guard let self, let m else { return false }
                            return PacketPolicy.sameConnection(start: (route, since),
                                                               end: (self.routeKey(self.active), m.connection.connectedDate?.timeIntervalSince1970))
                        }) { [weak self] outcome, network, full in
            guard let self else { return }
            if let network, network != self.packetNetwork { self.packetNetwork = network }
            if full { self.fullAt[name] = now }
            if case .tooBig(let n) = outcome, self.choice == name, !manual {
                self.onShrink?(name, current, n)
                self.restartExit()
            }
            self.writeStatus(exit: self.choice); self.onChange?()
        }
    }

    private func start(_ m: NETunnelProviderManager, _ completion: @escaping (Error?) -> Void) {
        m.isEnabled = true
        m.saveToPreferences { error in
            if let error { return self.finish(error, completion) }
            m.loadFromPreferences { error in
                if let error { return self.finish(error, completion) }
                do { try m.connection.startVPNTunnel() } catch { return self.finish(error, completion) }
                self.finish(nil, completion)
            }
        }
    }

    private func finish(_ error: Error?, _ completion: @escaping (Error?) -> Void) {
        DispatchQueue.main.async { self.refresh(); completion(error) }
    }

    /// After a network change: if the Mac is now in another country, reconnect so that country's
    /// traffic stays local instead.
    private var countryCheck: DispatchWorkItem?
    func checkCountry() {
        guard localStaysLocal, online else { return }
        countryCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.global(qos: .utility).async {
                guard let ifname = Self.physicalInterface(), let cc = LocalDirect.country(interface: ifname) else { return }
                DispatchQueue.main.async {
                    guard let self, cc != self.localCountry, self.active != "none" else { return }
                    // Unknown (the app just started with the exit already up): learn it, don't reconnect.
                    guard self.localCountry != nil else { self.localCountry = cc; return }
                    Self.log("\(self.choice): now in \(cc), was \(self.localCountry ?? "?")")
                    self.restartExit()
                }
            }
        }
        countryCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)   // let the new network settle
    }

    // MARK: exits

    /// Add or replace an exit from wg-quick text. wg-quick's shell hooks are dropped.
    /// `full`: carry the internet through this file's peer (AllowedIPs = everything), e.g. to make
    /// the home link's key also serve as the home exit. Without it, a file that routes everything is
    /// an exit and any other file is a site (home network only).
    func add(name: String, wgQuick text: String, full: Bool = false, completion: @escaping (Error?) -> Void) {
        let hooks: Set<String> = ["preup", "postup", "predown", "postdown", "saveconfig", "table"]
        let cleaned = text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let key = line.split(separator: "=").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            return !hooks.contains(key)
        }.joined(separator: "\n")
        var config: TunnelConfiguration
        do {
            config = try TunnelConfiguration(fromWgQuickConfig: cleaned, called: name)
        } catch {
            return completion(error)
        }
        if full {
            let everything = ["0.0.0.0/0", "::/0"].compactMap(IPAddressRange.init(from:))
            let peers = config.peers.map { p -> PeerConfiguration in var p = p; p.allowedIPs = everything; return p }
            config = TunnelConfiguration(name: name, interface: config.interface, peers: peers)
        }
        let routesAll = config.peers.contains { p in p.allowedIPs.contains { $0.networkPrefixLength == 0 } }
        let role = routesAll ? "exit" : "site"
        Self.normalizeDNS(&config, role: role)
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = DragonLeap.tunnelBundleID
        proto.serverAddress = config.peers.first?.endpoint?.stringRepresentation ?? "WireGuard"
        proto.providerConfiguration = [DragonLeap.wgQuickKey: config.asWgQuickConfig(), DragonLeap.exitNameKey: name, DragonLeap.roleKey: role]
        if let e6 = EndpointFamily.endpoint6(fromFile: text), Endpoint(from: e6) != nil { proto.providerConfiguration?[Self.endpoint6Key] = e6 }
        let m = manager(name) ?? NETunnelProviderManager()
        m.localizedDescription = name
        m.protocolConfiguration = proto
        m.saveToPreferences { error in
            DispatchQueue.main.async { self.load { completion(error) } }
        }
    }

    /// The home link from an exit's own key: the same peer, carrying only the home routes. One key
    /// then does both jobs (one app runs one tunnel, so they never run together), the Mac keeps one
    /// address on the home network, and the router needs no second peer.
    func addHomeLink(from exit: String, routes: [String], name: String = "home-link", completion: @escaping (Error?) -> Void) {
        let prefixes = routes.compactMap(IPAddressRange.init(from:))
        guard let m = manager(exit), let text = wgQuick(m), !prefixes.isEmpty, prefixes.allSatisfy({ $0.networkPrefixLength > 0 }),
              let config = try? TunnelConfiguration(fromWgQuickConfig: text, called: name) else {
            return completion(NSError(domain: "DragonLeap", code: 2, userInfo: [NSLocalizedDescriptionKey: "No exit named \(exit), or the routes are not home routes"]))
        }
        let peers = config.peers.map { p -> PeerConfiguration in var p = p; p.allowedIPs = prefixes; return p }
        let site = TunnelConfiguration(name: name, interface: config.interface, peers: peers)
        // Only one home link: replace any other.
        for old in managers where role(old) == "site" && old.localizedDescription != name { old.removeFromPreferences(completionHandler: nil) }
        add(name: name, wgQuick: site.asWgQuickConfig(), completion: completion)
    }

    /// The same exit reached through a relay: a copy of `exit` (same key, same peer, same routes) whose
    /// packets go to `endpoint`, a UDP forwarder that passes them on unchanged (e.g. a small cloud VM when the
    /// direct road to home is the slow one). The relay holds no keys and sees only encrypted packets.
    func addRelay(from exit: String, name: String, endpoint: String, completion: @escaping (Error?) -> Void) {
        guard let m = manager(exit), let text = wgQuick(m), let ep = Endpoint(from: endpoint),
              let config = try? TunnelConfiguration(fromWgQuickConfig: text, called: name), config.peers.count == 1 else {
            return completion(NSError(domain: "DragonLeap", code: 3, userInfo: [NSLocalizedDescriptionKey: "No single-peer exit named \(exit), or a bad endpoint \(endpoint)"]))
        }
        let peers = config.peers.map { p -> PeerConfiguration in var p = p; p.endpoint = ep; return p }
        // A packet size the app measured for the source is not one the user wrote: don't copy it, or the
        // copy counts as "set by hand" and never adjusts to its own road.
        var iface = config.interface
        if (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[Self.mtuAutoKey] != nil { iface.mtu = nil }
        add(name: name, wgQuick: TunnelConfiguration(name: name, interface: iface, peers: peers).asWgQuickConfig(), completion: completion)
    }

    func wgQuick(_ m: NETunnelProviderManager) -> String? {
        (m.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[DragonLeap.wgQuickKey] as? String
    }

    static func localIPv4() -> [IPv4Address] {
        var out: [IPv4Address] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return out }
        defer { freeifaddrs(head) }
        var p = head
        while let i = p {
            defer { p = i.pointee.ifa_next }
            let name = String(cString: i.pointee.ifa_name)
            guard let sa = i.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  !name.hasPrefix("utun"), !name.hasPrefix("lo") else { continue }
            var a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if let ip = IPv4Address(Data(bytes: &a, count: 4)) { out.append(ip) }
        }
        return out
    }

    static func contains(_ r: IPAddressRange, _ a: IPv4Address) -> Bool {
        guard let net = r.address as? IPv4Address else { return false }
        let bits = Int(r.networkPrefixLength)
        let mask: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
        func n(_ x: IPv4Address) -> UInt32 { x.rawValue.reduce(0) { $0 << 8 | UInt32($1) } }
        return n(net) & mask == n(a) & mask
    }

    /// An exit always resolves names through itself: its own DNS, or the fallback resolvers (reached
    /// through the tunnel). A site never takes over DNS: the local network's resolvers stay.
    static func normalizeDNS(_ config: inout TunnelConfiguration, role: String) {
        if role == "site" {
            config.interface.dns = []
            config.interface.dnsSearch = []
        } else if config.interface.dns.isEmpty {
            config.interface.dns = DragonLeap.fallbackDNS.compactMap(DNSServer.init(from:))
        }
    }

    /// Older imports may lack the role or an exit's DNS; fix the stored text before starting.
    private func ensureDNS(_ m: NETunnelProviderManager) {
        guard let proto = m.protocolConfiguration as? NETunnelProviderProtocol,
              var pc = proto.providerConfiguration,
              let text = pc[DragonLeap.wgQuickKey] as? String,
              var config = try? TunnelConfiguration(fromWgQuickConfig: text, called: m.localizedDescription) else { return }
        let role = role(m)
        Self.normalizeDNS(&config, role: role)
        let fixed = config.asWgQuickConfig()
        if fixed != text || pc[DragonLeap.roleKey] == nil {
            pc[DragonLeap.wgQuickKey] = fixed
            pc[DragonLeap.roleKey] = role
            proto.providerConfiguration = pc
        }
    }

    func remove(_ name: String, completion: @escaping (Error?) -> Void) {
        if choice == name { defaults.set("none", forKey: "exit") }
        if via(name) != nil { var all = vias; all[name] = nil; defaults.set(all, forKey: "via") }
        guard let m = manager(name) else { return completion(nil) }
        m.connection.stopVPNTunnel()
        m.removeFromPreferences { error in
            DispatchQueue.main.async { self.load { self.refresh(); completion(error) } }
        }
    }

    // MARK: status

    func endpointHost(_ m: NETunnelProviderManager) -> String? {
        guard let text = wgQuick(m),
              let line = text.split(separator: "\n").first(where: { $0.lowercased().replacingOccurrences(of: " ", with: "").hasPrefix("endpoint=") })
        else { return nil }
        var v = line.split(separator: "=", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if v.hasPrefix("[") { return v.dropFirst().split(separator: "]").first.map(String.init) }
        if let i = v.lastIndex(of: ":") { v = String(v[..<i]) }
        return v.isEmpty ? nil : v
    }

    /// Ping every exit's endpoint through the physical interface (ping -b), at most once a minute.
    func measurePaths(force: Bool = false) {
        guard force || Date().timeIntervalSince(pathsMeasured) > 60 else { return }
        pathsMeasured = Date()
        let targets = managers.filter { role($0) == "exit" }.compactMap { m -> (String, String)? in
            guard let n = m.localizedDescription, let h = endpointHost(m) else { return nil }
            return (n, h)
        }
        DispatchQueue.global(qos: .utility).async {
            guard let ifname = Self.physicalInterface() else { return }
            var out: [String: Int] = [:]
            for (name, host) in targets {
                let r = Self.run("/sbin/ping", ["-c", "3", "-q", "-t", "6", "-b", ifname, host])
                // round-trip min/avg/max/stddev = 431.5/444.5/457.5/8.8 ms
                if let stats = r.split(separator: "\n").first(where: { $0.contains("min/avg/max") }),
                   let nums = stats.split(separator: "=").last?.split(separator: "/"), nums.count >= 2,
                   let avg = Double(nums[1].trimmingCharacters(in: .whitespaces)) { out[name] = Int(avg.rounded()) }
            }
            DispatchQueue.main.async { self.pathMs = out; self.onChange?() }
        }
    }

    /// The interface the physical default route uses (en0 and the like), ignoring tunnels.
    static func physicalInterface() -> String? {
        for line in run("/usr/sbin/netstat", ["-rn", "-f", "inet"]).split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            if f.count >= 4, f[0] == "default", let ifc = f.last,
               !["utun", "lo", "ipsec", "ppp"].contains(where: { ifc.hasPrefix($0) }) { return String(ifc) }
        }
        return nil
    }

    static func run(_ path: String, _ args: [String]) -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Recompute health from the system's view of the tunnels and write status.json.
    func refresh() {
        measurePaths()
        let want = choice
        func done(_ h: String, _ d: String) {
            health = h; detail = d
            writeStatus(exit: want)
            onChange?()
        }
        if !online { return done("offline", "no Wi-Fi or network") }
        if want == "none" {
            latencyMs = nil
            guard let site, keepHomeLink, let sm = manager(site) else { return done("working", "") }
            if atHome { return done("working", "on the home network") }
            return done("working", sm.connection.status == .connected ? "home link up" : "home link \(String(describing: sm.connection.status))")
        }
        guard let m = manager(want) else { return done("trouble", "\(want) is not set up") }
        switch m.connection.status {
        case .connecting, .reasserting:
            done("connecting", "\(want): starting")
        case .connected:
            handshakeAge(m) { age in
                let starting = m.connection.connectedDate.map { Date().timeIntervalSince($0) < 30 } ?? false
                if self.family[want] == "IPv6", let up = m.connection.connectedDate,
                   EndpointFamily.shouldFallBack(connectedFor: Date().timeIntervalSince(up), handshakeAge: age) {
                    Self.log("\(want): no handshake over IPv6; back to IPv4 on this network for a day")
                    self.noteIPv6Failed(want)
                    self.restartExit()
                    return done("connecting", "\(want): IPv6 didn't answer, trying IPv4")
                }
                if let age, age <= 180 {
                    self.defaults.set(Date().timeIntervalSince1970, forKey: "lastWorked.\(want)")
                    self.probePackets(m, want)
                    self.measureLatency { done("working", "") }
                }
                else if starting { done("connecting", "\(want): starting") }
                else { done("trouble", "\(want): no reply from the far end") }
            }
        default:
            done("trouble", "\(want) did not come up")
        }
    }

    /// Time to open a TCP connection to a public anycast host through the exit: a rough round trip.
    private func measureLatency(_ then: @escaping () -> Void) {
        let start = Date()
        let c = NWConnection(host: "1.1.1.1", port: 443, using: .tcp)
        var finished = false
        let finish: (Int?) -> Void = { ms in
            DispatchQueue.main.async {
                guard !finished else { return }
                finished = true; c.cancel()
                self.latencyMs = ms; then()
            }
        }
        c.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(Int(Date().timeIntervalSince(start) * 1000))
            case .failed, .cancelled: finish(nil)
            default: break
            }
        }
        c.start(queue: .global())
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { finish(nil) }
    }

    /// Seconds since the tunnel's latest WireGuard handshake, from the extension's runtime config.
    private func handshakeAge(_ m: NETunnelProviderManager, _ reply: @escaping (TimeInterval?) -> Void) {
        guard let session = m.connection as? NETunnelProviderSession else { return reply(nil) }
        do {
            try session.sendProviderMessage(Data([DragonLeap.runtimeConfigMessage])) { data in
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let latest = text.split(separator: "\n").compactMap { line -> Double? in
                    let kv = line.split(separator: "=", maxSplits: 1)
                    return kv.count == 2 && kv[0] == "last_handshake_time_sec" ? Double(kv[1]) : nil
                }.filter { $0 > 0 }.max()
                let bytes = text.split(separator: "\n").reduce(0) { sum, line in
                    let kv = line.split(separator: "=", maxSplits: 1)
                    return kv.count == 2 && (kv[0] == "rx_bytes" || kv[0] == "tx_bytes") ? sum + (Int(kv[1]) ?? 0) : sum
                }
                DispatchQueue.main.async {
                    self.noteTraffic(bytes)
                    reply(latest.map { Date().timeIntervalSince1970 - $0 })
                }
            }
        } catch {
            reply(nil)
        }
    }

    private func writeStatus(exit: String) {
        guard let url = Self.statusURL else { return }
        let status: [String: Any] = [
            "engine": "app",
            "exit": exit, "active": active, "health": health, "detail": detail,
            "updated_epoch": Int(Date().timeIntervalSince1970),
        ]
        var out = status
        if let latencyMs { out["latency_ms"] = latencyMs }
        if !pathMs.isEmpty { out["path_ms"] = pathMs }
        if let localCountry { out["local_direct"] = localCountry }
        out["tunnel_quiet"] = tunnelQuiet
        if let last = traffic.last, let first = traffic.first, last.t - first.t >= 20 {
            out["tunnel_bps"] = Int(Double(last.bytes - first.bytes) / (last.t - first.t))
        }
        out["traffic_samples"] = traffic.count
        if exit != "none", let m = manager(exit) {
            if let f = family[exit] { out["endpoint_family"] = f }
            out["mtu"] = mtu(m)
            if manualMTU(m) { out["mtu_manual"] = true }
            if let f = packets.fit(exit: exit, network: packetNetwork) {
                out["mtu_checked_epoch"] = Int(f.checked ?? f.measured)
                if f.mtu != mtu(m) { out["mtu_next"] = f.mtu }
            }
            if let q = packets.quality(exit: routeKey(exit), network: packetNetwork) {
                out["loss_pct"] = q.lossPct
                if let u = q.uploadKBps { out["upload_kbps"] = u; out["upload_ok"] = q.uploadOK ?? false }
                if let d = q.downloadKBps { out["download_kbps"] = d }
                if let b = q.lossBigPct { out["loss_big_pct"] = b }
                if let by = q.lossBySize { out["loss_by_size"] = by }
            }
        }
        if site != nil { out["home"] = homeReport() }
        if let site { out["site"] = site }
        if let outer = via(exit) { out["via"] = outer }
        out["vias"] = vias
        let sel = selection
        out["selection"] = ["exit": sel.exit ?? "none", "road": sel.road, "layer": sel.layer ?? "off", "warp": sel.warp] as [String: Any]
        func numbers(_ q: RoadMeasure) -> [String: Any] {
            var d: [String: Any] = ["end_to_end": q.endToEnd]
            if let v = q.ms { d["ms"] = v }
            if let v = q.loss { d["loss_pct"] = v }
            if let v = q.upload { d["upload_kbps"] = v }
            if let v = q.download { d["download_kbps"] = v }
            if let v = q.lossBig { d["loss_big_pct"] = v }
            if let v = q.lossBySize { d["loss_by_size"] = v }
            if let v = q.shape { d["loss_shape"] = v.rawValue }
            if let v = q.ceiling { d["stream_ceiling_kbps"] = v }
            if let v = q.measured { d["measured_epoch"] = Int(v) }
            if let b = q.block { d["blocked"] = "\(b)" }
            return d
        }
        // every layer set up, with its numbers on top of the chosen exit and road
        out["layers"] = Routes.layers(exits).map { l -> [String: Any] in
            var d = numbers(measure(layer: l, exit: sel.exit, road: sel.road))
            d["name"] = l; d["label"] = Routes.layerLabel(l)
            return d
        }
        out["roads"] = Dictionary(uniqueKeysWithValues: destinations.map { ($0, roads($0)) })
        out["road_quality"] = Dictionary(uniqueKeysWithValues: destinations.map { e in
            (e, Dictionary(uniqueKeysWithValues: roads(e).map { r -> (String, [String: Any]) in
                (r, numbers(measure(exit: e, road: r)))
            }))
        })
        out["relays"] = Dictionary(uniqueKeysWithValues: destinations.map { ($0, Routes.relays($0, exits: exits)) })
        out["exits"] = exits
        out["keep_home_link"] = keepHomeLink
        guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return }
        for u in [url, Self.publicStatusURL] {
            try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: u, options: .atomic)
        }
    }
}
