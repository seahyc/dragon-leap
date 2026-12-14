// Three separate choices (exit, road, WARP) on top of what the engine runs: one tunnel configuration (the
// "exit" default) plus the "via" table. Pure functions, tested on their own (tests/swift/SelectionTests.swift).
//
//   出口 exit  where traffic comes out: de-home, de-office
//   路 road    how packets reach it: straight, or a relay copy named "<exit>-<road>" (de-home-oracle);
//              the copy has the same key and peer, so it is the same exit by another road
//   WARP       a layer: the WARP tunnel carried inside the chosen exit (dragonctl via warp <exit>), so
//              sites see Cloudflare. One tunnel stack the app builds, never two full tunnels side by side.
import Foundation

struct Selection: Equatable {
    var exit: String?        // nil = off (or WARP on its own, see warp)
    var road: String = Selection.direct
    var warp: Bool = false
    static let direct = "direct"
}

enum Routes {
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

    /// The roads to `exit`: straight first, then each relay copy's road, sorted.
    static func roads(_ exit: String, exits: [String]) -> [String] {
        [Selection.direct] + exits.compactMap { n -> String? in
            let s = split(n, exits: exits)
            return s.exit == exit && s.road != Selection.direct ? s.road : nil
        }.sorted()
    }

    /// The configuration for an exit by a road (the road falls back to straight if the copy is gone).
    static func manager(exit: String, road: String, exits: [String]) -> String {
        let copy = "\(exit)-\(road)"
        return road != Selection.direct && exits.contains(copy) ? copy : exit
    }

    static func layer(_ exits: [String]) -> String? { exits.first(where: isLayer) }

    /// What the engine runs now -> the three choices.
    static func decompose(choice: String, vias: [String: String], exits: [String]) -> Selection {
        guard choice != "none", exits.contains(choice) else { return Selection(exit: nil) }
        if isLayer(choice) {
            guard let carrier = vias[choice], exits.contains(carrier) else { return Selection(exit: nil, warp: true) }
            let s = split(carrier, exits: exits)
            return Selection(exit: s.exit, road: s.road, warp: true)
        }
        let s = split(choice, exits: exits)
        return Selection(exit: s.exit, road: s.road, warp: false)
    }

    /// The three choices -> the configuration to run, and what the WARP layer must go through (nil = unchanged).
    static func compose(_ sel: Selection, exits: [String]) -> (choice: String, carrier: String?) {
        let layer = layer(exits)
        guard let exit = sel.exit, exits.contains(exit) else {
            return (sel.warp && layer != nil ? layer! : "none", nil)
        }
        let carrier = manager(exit: exit, road: sel.road, exits: exits)
        if sel.warp, let layer { return (layer, carrier) }
        return (carrier, nil)
    }

    /// The road to use when the user picks `exit`: the one last used with it if it is still there, else straight.
    static func road(for exit: String, remembered: [String: String], exits: [String]) -> String {
        guard let r = remembered[exit], roads(exit, exits: exits).contains(r) else { return Selection.direct }
        return r
    }

    /// The panel's journey: 此地 → (relay) → exit → (WARP) → 网站, as stations.
    static func stations(_ sel: Selection) -> [String] {
        guard let exit = sel.exit else { return sel.warp ? ["here", "warp", "site"] : ["here", "site"] }
        var out = ["here"]
        if sel.road != Selection.direct { out.append("road:\(sel.road)") }
        out.append("exit:\(exit)")
        if sel.warp { out.append("warp") }
        out.append("site")
        return out
    }
}
