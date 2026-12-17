// Three separate choices (exit, road, layer) on top of what the engine runs: one tunnel configuration (the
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
//   外罩 layer  optional, one at most, from a registry of layers: any WireGuard configuration registered
//              as a layer (WARP today; another provider, another WARP account or region, your own server
//              later). It runs carried inside the chosen exit and road, so sites see the layer's address.
//              A configuration is a layer by name: "layer-<name>" (dragonctl layer add), or the original
//              "warp" / "warp-<x>", so existing setups need no migration. Layers never show as exits.
//              Not with a tunnel road: that would be three tunnels deep (layer in home in office), which
//              the engine refuses (one level of carrying), so the panel says why instead of trying.
//              Never switched on automatically.
import Foundation

struct Selection: Equatable {
    var exit: String?        // nil = off (or a layer on its own, see layer)
    var road: String = Selection.direct
    var layer: String? = nil // a layer configuration's name, nil = no 外罩
    static let direct = "direct"
    /// Older callers and the status file: is any layer on?
    var warp: Bool { layer != nil }
}

enum Hop: Equatable {
    case relay(String)       // a forwarder's name: "oracle"
    case tunnel(String)      // the exit that carries this one: "de-office"
}

/// Why a road (or WARP) can't be used with the rest of a selection right now.
enum Block: Equatable {
    case missing             // the exit has no such road (relay not added for it, carrier gone)
    case layerOnTunnel       // a layer inside an exit inside another exit: three deep
    case noSuchLayer         // the layer isn't set up (removed, or a typo)
    case carrierIsExit       // an exit can't carry itself
}

enum Routes {
    static let tunnelPrefix = "via:"

    static let layerPrefix = "layer-"

    /// Configurations that are layers rather than exits.
    static func isLayer(_ name: String) -> Bool {
        name == "warp" || name.hasPrefix("warp-") || (name.hasPrefix(layerPrefix) && name.count > layerPrefix.count)
    }

    /// Every layer set up, in a stable order (WARP first, as the one most people have).
    static func layers(_ exits: [String]) -> [String] {
        exits.filter(isLayer).sorted { a, b in
            let wa = a == "warp" || a.hasPrefix("warp-"), wb = b == "warp" || b.hasPrefix("warp-")
            return wa != wb ? wa : a < b
        }
    }

    /// A layer's name for people: "warp" -> "WARP", "warp-jp" -> "WARP jp", "layer-mullvad" -> "mullvad".
    static func layerLabel(_ name: String) -> String {
        if name == "warp" { return "WARP" }
        if name.hasPrefix("warp-") { return "WARP " + name.dropFirst(5) }
        if name.hasPrefix(layerPrefix) { return String(name.dropFirst(layerPrefix.count)) }
        return name
    }

    /// What a person or agent typed -> a layer's configuration name, nil if none matches.
    /// "off"/"none"/"无" are handled by the caller (they mean no layer).
    static func resolve(layer typed: String, exits: [String]) -> String? {
        let all = layers(exits)
        if all.contains(typed) { return typed }
        if all.contains(layerPrefix + typed) { return layerPrefix + typed }
        let t = typed.lowercased()
        let byLabel = all.filter { layerLabel($0).lowercased() == t }
        return byLabel.count == 1 ? byLabel[0] : nil
    }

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

    /// Why this road (with this layer, if any) can't be used now (nil = it can).
    static func block(exit: String, road: String, layer: String?, exits: [String]) -> Block? {
        if let layer, !layers(exits).contains(layer) { return .noSuchLayer }
        if let c = carrier(road) {
            if c == exit { return .carrierIsExit }
            if !destinations(exits).contains(c) { return .missing }
            if layer != nil { return .layerOnTunnel }
            return nil
        }
        return roads(exit, exits: exits).contains(road) ? nil : .missing
    }

    /// Why a layer can't go on top of this exit and road (nil = it can). Off is always fine.
    static func block(layer: String?, exit: String?, road: String, exits: [String]) -> Block? {
        guard let layer else { return nil }
        if !layers(exits).contains(layer) { return .noSuchLayer }
        if exit != nil, carrier(road) != nil { return .layerOnTunnel }
        return nil
    }

    /// The configuration that runs for an exit by a road: the relay copy, else the exit itself (a tunnel
    /// road runs the exit itself, carried by the via table). Falls back to straight if the copy is gone.
    static func manager(exit: String, road: String, exits: [String]) -> String {
        let copy = "\(exit)-\(road)"
        return carrier(road) == nil && road != Selection.direct && exits.contains(copy) ? copy : exit
    }

    /// The key loss and upload for this exit, road and layer are kept under (PacketPolicy.routeKey's
    /// shape: what runs, ">" what carries it).
    static func qualityKey(exit: String, road: String, layer: String? = nil, exits: [String]) -> String {
        if let layer { return "\(layer)>\(manager(exit: exit, road: road, exits: exits))" }
        if let c = carrier(road) { return "\(exit)>\(c)" }
        return manager(exit: exit, road: road, exits: exits)
    }

    /// What the engine runs now -> the three choices.
    static func decompose(choice: String, vias: [String: String], exits: [String]) -> Selection {
        guard choice != "none", exits.contains(choice) else { return Selection(exit: nil) }
        if isLayer(choice) {
            guard let inner = vias[choice], exits.contains(inner) else { return Selection(exit: nil, layer: choice) }
            let s = split(inner, exits: exits)
            if s.road == Selection.direct, let c = vias[inner] { return Selection(exit: s.exit, road: tunnelRoad(through: c), layer: choice) }
            return Selection(exit: s.exit, road: s.road, layer: choice)
        }
        let s = split(choice, exits: exits)
        if s.road == Selection.direct, let c = vias[choice], exits.contains(c) {
            return Selection(exit: s.exit, road: tunnelRoad(through: c))
        }
        return Selection(exit: s.exit, road: s.road)
    }

    struct Plan: Equatable {
        var choice: String                 // the configuration to run ("none" = off)
        var vias: [String: String]         // the whole carrying table this selection needs
    }

    /// The three choices -> what to run and who carries whom. nil when the combination isn't allowed
    /// (see block). Only the chosen exit and the chosen layer ever carry or get carried, so stale entries
    /// from earlier choices can't block this one.
    static func compose(_ sel: Selection, exits: [String]) -> Plan? {
        if let layer = sel.layer, !layers(exits).contains(layer) { return nil }
        guard let exit = sel.exit, exits.contains(exit) else {
            return Plan(choice: sel.layer ?? "none", vias: [:])
        }
        if block(exit: exit, road: sel.road, layer: sel.layer, exits: exits) != nil { return nil }
        let inner = manager(exit: exit, road: sel.road, exits: exits)
        var vias: [String: String] = [:]
        if let c = carrier(sel.road), destinations(exits).contains(c), c != exit { vias[inner] = c }
        if let layer = sel.layer { vias[layer] = inner; return Plan(choice: layer, vias: vias) }
        return Plan(choice: inner, vias: vias)
    }

    /// The road to use when the user picks `exit`: the one last used with it if it is still there, else straight.
    static func road(for exit: String, remembered: [String: String], exits: [String]) -> String {
        guard let r = remembered[exit], roads(exit, exits: exits).contains(r) else { return Selection.direct }
        return r
    }

    /// The panel's journey: 此地 → (hops) → exit → (layer) → 网站, as stations.
    static func stations(_ sel: Selection) -> [String] {
        guard let exit = sel.exit else { return sel.layer.map { ["here", "layer:\($0)", "site"] } ?? ["here", "site"] }
        var out = ["here"]
        for hop in hops(sel.road) {
            switch hop {
            case .relay(let r): out.append("road:\(r)")
            case .tunnel(let c): out.append("carrier:\(c)")
            }
        }
        out.append("exit:\(exit)")
        if let l = sel.layer { out.append("layer:\(l)") }
        out.append("site")
        return out
    }
}

/// A small picture for each exit, for the panel only: 🏯 home, 🏢 office, ☁️ a cloud machine, else 🏮.
/// Read from the exit's own words, so new exits get one with nothing to edit; the user can set their own.
enum Marks {
    static let fallback = "🏮"
    static let relay = "🐎", layer = "🎭", here = "📍", site = "🌐"
    static let words: [(String, [String])] = [
        ("🏯", ["home", "house", "家", "老家", "家里"]),
        ("🏢", ["office", "work", "公司", "办公室", "单位"]),
        ("☁️", ["vps", "cloud", "server", "云", "云主机", "aws", "gcp", "azure", "hetzner", "linode", "vultr", "lightsail"]),
    ]
    /// The exit's mark: the user's own if set (one picture or character), else from its words.
    static func of(_ exit: String, override: String? = nil) -> String {
        if let o = override?.trimmingCharacters(in: .whitespaces), valid(o) { return o }
        let parts = exit.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." || $0 == " " }).map(String.init)
        for (mark, keys) in words where parts.contains(where: keys.contains) { return mark }
        return fallback
    }
    /// One grapheme only: a flag, an emoji with skin tone, or a single character all count as one.
    static func valid(_ s: String) -> Bool { s.count == 1 && !s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }
}
