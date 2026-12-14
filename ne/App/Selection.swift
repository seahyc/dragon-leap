// Three separate choices (exit, road, WARP) on top of what the engine runs: one tunnel configuration (the
// "exit" default) plus the "via" table. Pure functions, tested on their own (tests/swift/SelectionTests.swift).
//
//   出口 exit  where traffic comes out: de-home, de-office
//   路 road    how packets reach it: an ordered list of hops (none = 直达). Two kinds of hop:
//              relay   a UDP forwarder in front of the exit (dragonctl relay add): the exit's endpoint
//                      changes, still one WireGuard layer. Kept as a copy of the exit named
//                      "<exit>-<relay>" with the same key and peer, so it never shows as an exit.
//              tunnel  another exit carries this one (WireGuard inside WireGuard, the "via" table):
//                      road "via:de-office" = de-home inside the de-office tunnel.
//              Any other exit can carry an exit; relays exist only where one was added. Today a road has
//              at most one hop; the type allows more, the engine runs one level.
//   WARP       a layer: the WARP tunnel carried inside the chosen exit, so sites see Cloudflare. Not
//              with a tunnel road: that would be three tunnels deep (WARP in home in office), which the
//              engine refuses (one level of carrying), so the panel says why instead of trying.
import Foundation

struct Selection: Equatable {
    var exit: String?        // nil = off (or WARP on its own, see warp)
    var road: String = Selection.direct
    var warp: Bool = false
    static let direct = "direct"
}

enum Hop: Equatable {
    case relay(String)       // a forwarder's name: "oracle"
    case tunnel(String)      // the exit that carries this one: "de-office"
}

/// Why a road (or WARP) can't be used with the rest of a selection right now.
enum Block: Equatable {
    case missing             // the exit has no such road (relay not added for it, carrier gone)
    case warpOnTunnel        // WARP inside an exit inside another exit: three deep
    case carrierIsExit       // an exit can't carry itself
}

enum Routes {
    static let tunnelPrefix = "via:"

    /// Configurations that are layers rather than exits.
    static func isLayer(_ name: String) -> Bool { name == "warp" || name.hasPrefix("warp-") }

    /// "de-home-oracle" -> ("de-home", "oracle") when de-home exists; anything else is its own exit, straight.
    static func split(_ name: String, exits: [String]) -> (exit: String, road: String) {
        for base in exits where base != name && name.hasPrefix(base + "-") && !isLayer(base) {
            let road = String(name.dropFirst(base.count + 1))
            if !road.isEmpty, !road.contains("-") { return (base, road) }
        }
        return (name, Selection.direct)
    }

    /// The exits shown in the list: destinations only, no relay copies, no layers.
    static func destinations(_ exits: [String]) -> [String] {
        exits.filter { !isLayer($0) && split($0, exits: exits).road == Selection.direct }
    }

    /// "via:de-office" -> "de-office"; nil for a relay or straight.
    static func carrier(_ road: String) -> String? {
        road.hasPrefix(tunnelPrefix) ? String(road.dropFirst(tunnelPrefix.count)) : nil
    }
    static func tunnelRoad(through exit: String) -> String { tunnelPrefix + exit }

    /// A road as hops, in the order packets meet them.
    static func hops(_ road: String) -> [Hop] {
        if road == Selection.direct || road.isEmpty { return [] }
        if let c = carrier(road) { return [.tunnel(c)] }
        return [.relay(road)]
    }

    /// The relays added for `exit` (its "<exit>-<relay>" copies), sorted.
    static func relays(_ exit: String, exits: [String]) -> [String] {
        exits.compactMap { n -> String? in
            let s = split(n, exits: exits)
            return s.exit == exit && s.road != Selection.direct ? s.road : nil
        }.sorted()
    }

    /// Every road to `exit`: straight, then its relays, then every other exit as a carrier.
    static func roads(_ exit: String, exits: [String]) -> [String] {
        [Selection.direct] + relays(exit, exits: exits)
            + destinations(exits).filter { $0 != exit }.sorted().map(tunnelRoad(through:))
    }

    /// What a person or agent typed -> a road id: "direct"/"直达", a relay name ("oracle"), or another exit,
    /// by name or by its last word ("office" -> "via:de-office"). nil if nothing matches.
    static func resolve(road typed: String, exit: String, exits: [String]) -> String? {
        let all = roads(exit, exits: exits)
        if all.contains(typed) { return typed }
        if typed == "straight" || typed == "直达" || typed == "none" { return Selection.direct }
        let others = destinations(exits).filter { $0 != exit }
        if others.contains(typed) { return tunnelRoad(through: typed) }
        let byWord = others.filter { $0.hasSuffix("-" + typed) }
        return byWord.count == 1 ? tunnelRoad(through: byWord[0]) : nil
    }

    /// Why this road can't be used now (nil = it can).
    static func block(exit: String, road: String, warp: Bool, exits: [String]) -> Block? {
        if let c = carrier(road) {
            if c == exit { return .carrierIsExit }
            if !destinations(exits).contains(c) { return .missing }
            if warp { return .warpOnTunnel }
            return nil
        }
        return roads(exit, exits: exits).contains(road) ? nil : .missing
    }

    /// The configuration that runs for an exit by a road: the relay copy, else the exit itself (a tunnel
    /// road runs the exit itself, carried by the via table). Falls back to straight if the copy is gone.
    static func manager(exit: String, road: String, exits: [String]) -> String {
        let copy = "\(exit)-\(road)"
        return carrier(road) == nil && road != Selection.direct && exits.contains(copy) ? copy : exit
    }

    /// The key loss and upload for this exit and road are kept under (PacketPolicy.routeKey's shape).
    static func qualityKey(exit: String, road: String, exits: [String]) -> String {
        if let c = carrier(road) { return "\(exit)>\(c)" }
        return manager(exit: exit, road: road, exits: exits)
    }

    static func layer(_ exits: [String]) -> String? { exits.first(where: isLayer) }

    /// What the engine runs now -> the three choices.
    static func decompose(choice: String, vias: [String: String], exits: [String]) -> Selection {
        guard choice != "none", exits.contains(choice) else { return Selection(exit: nil) }
        if isLayer(choice) {
            guard let inner = vias[choice], exits.contains(inner) else { return Selection(exit: nil, warp: true) }
            let s = split(inner, exits: exits)
            if s.road == Selection.direct, let c = vias[inner] { return Selection(exit: s.exit, road: tunnelRoad(through: c), warp: true) }
            return Selection(exit: s.exit, road: s.road, warp: true)
        }
        let s = split(choice, exits: exits)
        if s.road == Selection.direct, let c = vias[choice], exits.contains(c) {
            return Selection(exit: s.exit, road: tunnelRoad(through: c), warp: false)
        }
        return Selection(exit: s.exit, road: s.road, warp: false)
    }

    struct Plan: Equatable {
        var choice: String                 // the configuration to run ("none" = off)
        var vias: [String: String]         // the whole carrying table this selection needs
    }

    /// The three choices -> what to run and who carries whom. nil when the combination isn't allowed
    /// (see block). Only the chosen exit and the WARP layer ever carry or get carried, so stale entries
    /// from earlier choices can't block this one.
    static func compose(_ sel: Selection, exits: [String]) -> Plan? {
        let layer = layer(exits)
        guard let exit = sel.exit, exits.contains(exit) else {
            return Plan(choice: sel.warp && layer != nil ? layer! : "none", vias: [:])
        }
        if block(exit: exit, road: sel.road, warp: sel.warp && layer != nil, exits: exits) != nil { return nil }
        let inner = manager(exit: exit, road: sel.road, exits: exits)
        var vias: [String: String] = [:]
        if let c = carrier(sel.road), destinations(exits).contains(c), c != exit { vias[inner] = c }
        if sel.warp, let layer { vias[layer] = inner; return Plan(choice: layer, vias: vias) }
        return Plan(choice: inner, vias: vias)
    }

    /// The road to use when the user picks `exit`: the one last used with it if it is still there, else straight.
    static func road(for exit: String, remembered: [String: String], exits: [String]) -> String {
        guard let r = remembered[exit], roads(exit, exits: exits).contains(r) else { return Selection.direct }
        return r
    }

    /// The panel's journey: 此地 → (hops) → exit → (WARP) → 网站, as stations.
    static func stations(_ sel: Selection) -> [String] {
        guard let exit = sel.exit else { return sel.warp ? ["here", "warp", "site"] : ["here", "site"] }
        var out = ["here"]
        for hop in hops(sel.road) {
            switch hop {
            case .relay(let r): out.append("road:\(r)")
            case .tunnel(let c): out.append("carrier:\(c)")
            }
        }
        out.append("exit:\(exit)")
        if sel.warp { out.append("warp") }
        out.append("site")
        return out
    }
}
