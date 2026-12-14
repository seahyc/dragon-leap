// The route advisor. Design rule: the app collects the data and exposes it; the
// thinking can happen anywhere. A simple heuristic here proposes the obvious cases; an agent with
// `dragonctl routes` sees the same data and can propose more. Nothing changes a route by itself:
// the user approves each proposal in the panel (or tells an agent to add a rule directly).
//
// Loop, every five minutes while an exit is on:
//  1. Observe: the remote addresses of this Mac's open TCP connections (lsof), grouped by the
//     network that owns them (ASN), looked up in a local copy of the public iptoasn.com table.
//     Nothing about the traffic leaves the Mac.
//  2. Measure: for the busiest groups, the TCP connect time to one of their addresses through the
//     exit and directly through the physical interface. Samples are kept per network the Mac is on
//     (country and gateway), since "faster direct" depends on where you are.
//  3. Propose: when, on this network, direct has been reliably and clearly faster over enough
//     samples, a card asks: "Example CDN: 直连 18 毫秒，走出口 420 毫秒 [以后直连] [保持现状]".
//
// Rules send an ASN, a domain (resolved when the exit starts) or an IPv4 range direct. They're
// handed to the tunnel extension as excluded routes, with the local-country list. The same rules,
// observations and proposals are the model for the iPhone app.
//
// Everything is in ~/Library/Application Support/DragonLeap/routes.json, readable by dragonctl.
import Foundation

struct RouteRule: Codable, Equatable {
    var kind: String        // "asn" | "domain" | "cidr"
    var value: String       // "37963" | "example.com" | "1.2.3.0/24"
    var name: String        // shown to the user
    var added: Double
    var why: String?
    var by: String?         // "you", "龙" (the heuristic), or an agent's name

    var key: String { "\(kind):\(value)" }
}

struct Proposal: Codable, Equatable {
    var id: String          // the rule's key
    var rule: RouteRule
    var why: String         // "直连 18 毫秒，走出口 420 毫秒"
    var by: String          // "龙" or an agent's name
    var network: String     // where it was measured; "" = anywhere
    var created: Double
}

final class Advisor {
    struct Group: Codable {
        var name: String
        var country: String
        var connections: Int = 0          // times seen in a sample, all time
        var lastSeen: Double = 0
        var sampleIP: String = ""
        var samplePort: Int = 443
        var apps: [String: Int]? = [:]    // which apps talk to this network, and how often
        var samples: [Sample] = []
    }
    struct Sample: Codable { var t: Double; var net: String; var direct: Double?; var exit: Double? }
    struct State: Codable {
        var groups: [String: Group] = [:]       // by ASN
        var rules: [RouteRule] = []
        var proposals: [Proposal] = []
        var dismissed: [String: Double] = [:]   // rule key -> until
        var resolved: [String: [String: Double]]? = [:]   // domain -> address -> last seen
    }

    static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/DragonLeap/routes.json")
    private(set) var state = State()
    private var table: ASNTable?
    private var running = false
    var onChange: (() -> Void)?
    /// Rules changed: the exit must reconnect for routes to apply.
    var onRules: (() -> Void)?
    var exitOn: () -> Bool = { false }
    var country: () -> String? = { nil }
    /// The country already going direct (local stays local): not worth measuring.
    var directCountry: () -> String? = { nil }
    /// The network the Mac is on now: country and gateway, e.g. "DE·192.168.1.1".
    private(set) var network = ""

    init() {
        if let d = try? Data(contentsOf: Self.file),
           let s = try? JSONDecoder().decode(State.self, from: d) { state = s }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        guard let raw = try? enc.encode(state),
              var obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return }
        obj["network"] = network
        obj["summary"] = summary()
        obj["updated_epoch"] = Int(Date().timeIntervalSince1970)
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) { try? d.write(to: Self.file, options: .atomic) }
    }

    /// Per network, per ASN: medians and counts, the part an agent reads first.
    func summary() -> [[String: Any]] {
        var out: [[String: Any]] = []
        for (asn, g) in state.groups {
            for net in Set(g.samples.map(\.net)) {
                let s = g.samples.filter { $0.net == net }
                var row: [String: Any] = ["asn": Int(asn) ?? 0, "name": g.name, "country": g.country, "network": net,
                                          "samples": s.count, "connections": g.connections,
                                          "direct_ok": s.filter { $0.direct != nil }.count,
                                          "apps": (g.apps ?? [:]).sorted { $0.value > $1.value }.prefix(5).map(\.key)]
                if let d = Self.median(s.compactMap(\.direct)) { row["direct_ms"] = Int(d) }
                if let e = Self.median(s.compactMap(\.exit)) { row["exit_ms"] = Int(e) }
                out.append(row)
            }
        }
        return out.sorted { ($0["connections"] as? Int ?? 0) > ($1["connections"] as? Int ?? 0) }
    }

    // MARK: the loop

    func tick() {
        guard !running, exitOn() else { return }
        running = true
        let known = country(), skipCC = directCountry()
        DispatchQueue.global(qos: .utility).async {
            defer { DispatchQueue.main.async { self.running = false } }
            if self.table == nil { self.table = ASNTable.load() }
            guard let table = self.table, let ifname = Engine.physicalInterface() else { return }
            let cc = known ?? LocalDirect.country(interface: ifname) ?? "?"
            let net = "\(cc)·\(Self.gateway(ifname) ?? ifname)"
            self.resolveDomains()
            var s = self.state
            let now = Date().timeIntervalSince1970
            // 1. observe
            for (ip, port, app) in Self.connections() {
                guard let hit = table.lookup(ip), hit.asn > 0 else { continue }
                let key = String(hit.asn)
                var g = s.groups[key] ?? Group(name: hit.name, country: hit.country)
                g.connections += 1; g.lastSeen = now
                g.sampleIP = ip; g.samplePort = port
                if !app.isEmpty { g.apps = (g.apps ?? [:]).merging([app: 1], uniquingKeysWith: +) }
                s.groups[key] = g
            }
            // 2. measure the busiest groups seen in the last hour that no rule covers (six a round)
            let ruled = Set(s.rules.filter { $0.kind == "asn" }.map(\.value))
            let busy = s.groups.filter { now - $0.value.lastSeen < 3600 && !ruled.contains($0.key) && $0.value.country != skipCC }
                .sorted { $0.value.connections > $1.value.connections }.prefix(6)
            for (key, g) in busy {
                let exitMs = Self.connectMs(g.sampleIP, g.samplePort, interface: nil)
                let directMs = Self.connectMs(g.sampleIP, g.samplePort, interface: ifname)
                var g2 = g
                g2.samples.append(Sample(t: now, net: net, direct: directMs, exit: exitMs))
                g2.samples = Array(g2.samples.suffix(200))
                s.groups[key] = g2
            }
            s.groups = s.groups.filter { now - $0.value.lastSeen < 30 * 86400 }
            // 3. propose (the heuristic; agents add theirs through dragonctl)
            for p in Self.heuristic(s, net: net, now: now) where !s.proposals.contains(where: { $0.id == p.id }) {
                s.proposals.append(p)
            }
            DispatchQueue.main.async {
                self.network = net
                // keep rules and proposals changed on the main thread meanwhile
                s.rules = self.state.rules; s.dismissed = self.state.dismissed; s.resolved = self.state.resolved
                s.proposals = self.state.proposals + s.proposals.filter { p in !self.state.proposals.contains { $0.id == p.id } }
                s.proposals.removeAll { p in s.rules.contains { $0.key == p.id } || (s.dismissed[p.id] ?? 0) > now }
                self.state = s; self.save(); self.onChange?()
            }
        }
    }

    /// Direct reliably and clearly faster on this network: ≥6 samples over ≥30 min, direct answered
    /// ≥90% of the time, its median under 0.6× the exit's and at least 50 ms quicker.
    /// Only for networks registered in the country the Mac is in. A quick TCP connect doesn't prove a
    /// foreign service works direct: some refuse the country (they allow only certain countries) and some
    /// are filtered after the handshake. Those are left to an agent, which sees the same data
    /// (`dragonctl routes`) and knows more.
    static func heuristic(_ s: State, net: String, now: Double) -> [Proposal] {
        let cc = String(net.prefix { $0 != "·" })
        return s.groups.compactMap { key, g -> Proposal? in
            let id = "asn:\(key)"
            guard g.country == cc else { return nil }
            guard !s.rules.contains(where: { $0.key == id }), (s.dismissed[id] ?? 0) < now else { return nil }
            let here = g.samples.filter { $0.net == net && now - $0.t < 7 * 86400 }
            guard here.count >= 6, let first = here.first, now - first.t >= 30 * 60 else { return nil }
            let reach = Double(here.filter { $0.direct != nil }.count) / Double(here.count)
            guard reach >= 0.9, let d = median(here.compactMap(\.direct)), let e = median(here.compactMap(\.exit)),
                  d < 0.6 * e, e - d >= 50 else { return nil }
            let why = "直连 \(Int(d)) 毫秒，走出口 \(Int(e)) 毫秒"
            let rule = RouteRule(kind: "asn", value: key, name: short(g.name), added: now, why: why, by: "龙")
            return Proposal(id: id, rule: rule, why: why, by: "龙", network: net, created: now)
        }
    }

    // MARK: proposals and rules

    /// The proposal the panel shows: this network's first, then anywhere's.
    var proposal: Proposal? {
        state.proposals.first { $0.network == network } ?? state.proposals.first { $0.network.isEmpty }
    }

    func approve(_ id: String) {
        guard let p = state.proposals.first(where: { $0.id == id }) else { return }
        state.proposals.removeAll { $0.id == id }
        if !state.rules.contains(where: { $0.key == id }) {
            var r = p.rule; r.added = Date().timeIntervalSince1970; r.why = p.why; r.by = p.by
            state.rules.append(r)
        }
        save(); onChange?(); rulesChanged()
    }

    func dismiss(_ id: String, days: Double = 7) {
        state.proposals.removeAll { $0.id == id }
        state.dismissed[id] = Date().timeIntervalSince1970 + days * 86400
        save(); onChange?()
    }

    /// Read "example.com", "1.2.3.0/24", "1.2.3.4" or "AS64500" as a rule.
    func parse(_ text: String, by: String, why: String?) -> RouteRule? {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        let now = Date().timeIntervalSince1970
        if t.hasPrefix("as"), let n = Int(t.dropFirst(2)), n > 0 {
            if table == nil { table = ASNTable.load() }
            return RouteRule(kind: "asn", value: String(n), name: Self.short(table?.name(asn: n) ?? "AS\(n)"), added: now, why: why, by: by)
        }
        let cidr = t.contains("/") ? t : t + "/32"
        if LocalDirect.parse(cidr) != nil { return RouteRule(kind: "cidr", value: cidr, name: t, added: now, why: why, by: by) }
        if t.range(of: #"^([a-z0-9-]+\.)+[a-z]{2,}$"#, options: .regularExpression) != nil {
            return RouteRule(kind: "domain", value: t, name: t, added: now, why: why, by: by)
        }
        return nil
    }

    /// Add a rule now (the user, or an agent the user asked).
    func add(_ rule: RouteRule) {
        guard !state.rules.contains(where: { $0.key == rule.key }) else { return }
        state.rules.append(rule)
        state.proposals.removeAll { $0.id == rule.key }
        save(); onChange?(); rulesChanged()
    }

    /// Ask the user (an agent's suggestion): shown in the panel until approved or dismissed.
    func propose(_ rule: RouteRule, why: String, by: String, here: Bool) {
        guard !state.rules.contains(where: { $0.key == rule.key }) else { return }
        state.proposals.removeAll { $0.id == rule.key }
        state.dismissed[rule.key] = nil
        state.proposals.append(Proposal(id: rule.key, rule: rule, why: why, by: by, network: here ? network : "", created: Date().timeIntervalSince1970))
        save(); onChange?()
    }

    func remove(_ key: String) {
        guard state.rules.contains(where: { $0.key == key }) else { return }
        state.rules.removeAll { $0.key == key }
        save(); onChange?(); rulesChanged()
    }

    private func rulesChanged() {
        DispatchQueue.global(qos: .userInitiated).async {
            self.resolveDomains()
            DispatchQueue.main.async { self.save(); self.onRules?() }
        }
    }

    /// Resolve the domain rules with the resolver apps use now and remember each address for a day.
    /// Done while the exit is up (before a reconnect, and every sample): during the reconnect the
    /// local resolver can answer differently, and apps keep using the answers they got through the exit.
    /// Blocking: call off the main thread.
    func resolveDomains() {
        let now = Date().timeIntervalSince1970
        var got: [String: [String]] = [:]
        for r in state.rules where r.kind == "domain" {
            got[r.value] = Self.addresses(r.value)
        }
        let apply = {
            var all = self.state.resolved ?? [:]
            for (d, ips) in got { for ip in ips { all[d, default: [:]][ip] = now } }
            let live = Set(self.state.rules.filter { $0.kind == "domain" }.map(\.value))
            all = all.filter { live.contains($0.key) }.mapValues { $0.filter { now - $0.value < 86400 } }
            self.state.resolved = all
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.sync(execute: apply) }
    }

    /// What a domain rule covers: the name and www.name, never other subdomains. Blocking.
    static func addresses(_ domain: String) -> [String] {
        [domain, "www." + domain].flatMap { name in
            Engine.run("/usr/bin/dig", ["+short", "+time=3", "+tries=2", "A", name])
                .split(separator: "\n").map(String.init).filter { LocalDirect.parse($0 + "/32") != nil }
        }
    }

    /// IPv4 prefixes the rules send direct. Blocking: call off the main thread.
    func directPrefixes() -> [String] {
        var out: [String] = []
        for r in state.rules {
            switch r.kind {
            case "cidr": out.append(r.value)
            case "asn":
                if table == nil { table = ASNTable.load() }
                if let n = Int(r.value), let t = table { out += t.prefixes(asn: n) }
            case "domain":
                out += (state.resolved?[r.value] ?? [:]).keys.map { $0 + "/32" }
            default: break
            }
        }
        return Array(Set(out))
    }

    // MARK: helpers

    static func gateway(_ ifname: String) -> String? {
        for line in Engine.run("/usr/sbin/netstat", ["-rn", "-f", "inet"]).split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            if f.count >= 4, f[0] == "default", f.last.map(String.init) == ifname { return String(f[1]) }
        }
        return nil
    }

    /// Established TCP connections to public IPv4 addresses: (address, port, app). lsof, not netstat:
    /// netstat on macOS 27 lists no internet sockets. lsof sees this user's processes, which are the apps.
    static func connections() -> [(String, Int, String)] {
        var app = "", out: [(String, Int, String)] = []
        for line in Engine.run("/usr/sbin/lsof", ["-nP", "-i4TCP", "-sTCP:ESTABLISHED", "-Fcn"]).split(separator: "\n") {
            if line.hasPrefix("c") { app = String(line.dropFirst()); continue }
            guard line.hasPrefix("n"), let arrow = line.range(of: "->") else { continue }
            let remote = line[arrow.upperBound...]
            guard let colon = remote.lastIndex(of: ":"), let port = Int(remote[remote.index(after: colon)...]) else { continue }
            let ip = String(remote[..<colon])
            guard let r = LocalDirect.parse(ip + "/32"), !isPrivate(r.0) else { continue }
            out.append((ip, port, app.replacingOccurrences(of: " Helper", with: "")))
        }
        return out
    }

    static func isPrivate(_ a: UInt32) -> Bool {
        let b0 = a >> 24, b1 = (a >> 16) & 255
        return b0 == 10 || b0 == 127 || b0 == 0 || (b0 == 172 && (16...31).contains(b1)) || (b0 == 192 && b1 == 168)
            || (b0 == 100 && (64...127).contains(b1)) || (b0 == 169 && b1 == 254) || b0 >= 224
    }

    /// TCP connect time in ms, through `interface` (direct) or the routing table (the exit); nil = no connection in 3 s.
    static func connectMs(_ ip: String, _ port: Int, interface: String?) -> Double? {
        var args = ["-s", "-o", "/dev/null", "--connect-timeout", "3", "-m", "4", "-w", "%{time_connect}"]
        if let interface { args += ["--interface", interface] }
        args.append("telnet://\(ip):\(port)")
        let out = Engine.run("/usr/bin/curl", args).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let s = Double(out), s > 0 else { return nil }
        return s * 1000
    }

    static func median(_ xs: [Double]) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted(); return s[s.count / 2]
    }

    /// "AKAMAI-AS Akamai Technologies, Inc." stays; "X - Y" keeps Y. At most 40 characters.
    static func short(_ name: String) -> String {
        let parts = name.components(separatedBy: " - ")
        let s = parts.count > 1 ? parts.dropFirst().joined(separator: " - ") : name
        return String(s.prefix(40))
    }
}

/// The public iptoasn.com IPv4 table (range -> ASN, country, owner), cached for a week.
final class ASNTable {
    private var starts: [UInt32] = [], ends: [UInt32] = [], asns: [Int] = [], countries: [String] = [], names: [Int: String] = [:]

    static func load() -> ASNTable? {
        let gz = LocalDirect.cacheDir.appendingPathComponent("ip2asn-v4.tsv.gz")
        let age = (try? gz.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { Date().timeIntervalSince($0) }
        if age == nil || age! > 7 * 86400 {
            try? FileManager.default.createDirectory(at: LocalDirect.cacheDir, withIntermediateDirectories: true)
            let tmp = gz.appendingPathExtension("tmp")
            let code = Engine.run("/usr/bin/curl", ["-s", "-f", "-m", "120", "-o", tmp.path, "-w", "%{exitcode}", "https://iptoasn.com/data/ip2asn-v4.tsv.gz"])
            if code.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                _ = try? FileManager.default.removeItem(at: gz); try? FileManager.default.moveItem(at: tmp, to: gz)
            }
        }
        let text = Engine.run("/usr/bin/gunzip", ["-c", gz.path])
        guard !text.isEmpty else { return nil }
        let t = ASNTable()
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard f.count == 5, let asn = Int(f[2]), asn > 0,
                  let s = LocalDirect.parse(f[0] + "/32")?.0, let e = LocalDirect.parse(f[1] + "/32")?.0 else { continue }
            t.starts.append(s); t.ends.append(e); t.asns.append(asn); t.countries.append(String(f[3]))
            if t.names[asn] == nil { t.names[asn] = String(f[4]) }
        }
        return t.starts.isEmpty ? nil : t
    }

    func lookup(_ ip: String) -> (asn: Int, country: String, name: String)? {
        guard let a = LocalDirect.parse(ip + "/32")?.0 else { return nil }
        var lo = 0, hi = starts.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= a { lo = mid + 1 } else { hi = mid - 1 }
        }
        guard hi >= 0, a <= ends[hi] else { return nil }
        return (asns[hi], countries[hi], names[asns[hi]] ?? "AS\(asns[hi])")
    }

    func name(asn: Int) -> String? { names[asn] }

    func prefixes(asn: Int) -> [String] {
        var out: [String] = []
        for i in asns.indices where asns[i] == asn { out += LocalDirect.toCIDRs(UInt64(starts[i]), UInt64(ends[i])) }
        return out
    }
}
