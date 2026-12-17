// Tests for ne/App/Selection.swift. Run: tests/swift/run.sh (macOS, needs swiftc).
import Foundation

var failures = 0
func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { failures += 1; print("FAIL line \(line): \(what)") }
}

let all = ["de-home", "de-home-oracle", "de-office", "warp"]
typealias R = Routes

// list shows destinations only
expect(R.destinations(all) == ["de-home", "de-office"], "no relay copies, no WARP in the list")
expect(R.split("de-home-oracle", exits: all) == ("de-home", "oracle"), "relay copy -> exit + road")
expect(R.split("de-office", exits: all) == ("de-office", "direct"), "de-office is its own exit (no de exit)")
expect(R.split("de-home-oracle", exits: ["de-home-oracle"]) == ("de-home-oracle", "direct"), "copy without its exit stands alone")
expect(R.roads("de-home", exits: all) == ["direct", "oracle", "via:de-office"], "home: straight, by Oracle, or inside office")
expect(R.roads("de-office", exits: all) == ["direct", "via:de-home"], "office: straight or inside home")
expect(R.roads("de-home", exits: ["de-home", "warp"]) == ["direct"], "one exit: nothing to carry it; WARP is never a carrier")
let three = all + ["de-vps", "de-vps-edge"]
expect(R.roads("de-home", exits: three) == ["direct", "oracle", "via:de-office", "via:de-vps"], "roads grow with exits, no list to edit")
expect(R.relays("de-vps", exits: three) == ["edge"], "relays come from the registry of copies")

// hops
expect(R.hops("direct") == [], "straight: no hops")
expect(R.hops("oracle") == [.relay("oracle")], "relay hop")
expect(R.hops("via:de-office") == [.tunnel("de-office")], "tunnel hop")

// resolve what people type
expect(R.resolve(road: "office", exit: "de-home", exits: all) == "via:de-office", "office -> inside de-office")
expect(R.resolve(road: "oracle", exit: "de-home", exits: all) == "oracle", "relay by name")
expect(R.resolve(road: "oracle", exit: "de-office", exits: all) == nil, "office has no Oracle relay")
expect(R.resolve(road: "office", exit: "de-office", exits: all) == nil, "an exit can't carry itself")

// blocks
expect(R.block(exit: "de-home", road: "via:de-office", layer: "warp", exits: all) == .layerOnTunnel, "WARP on a tunnel road: three deep")
expect(R.block(exit: "de-home", road: "via:de-office", layer: nil, exits: all) == nil, "tunnel road alone is fine")
expect(R.block(exit: "de-home", road: "oracle", layer: "warp", exits: all) == nil, "WARP on a relay road is two layers")
expect(R.block(exit: "de-home", road: "via:de-home", layer: nil, exits: all) == .carrierIsExit, "not through itself")
expect(R.block(exit: "de-office", road: "oracle", layer: nil, exits: all) == .missing, "no such relay")

// decompose what runs today
expect(R.decompose(choice: "de-home-oracle", vias: ["warp": "de-office"], exits: all) == Selection(exit: "de-home", road: "oracle"), "home by Oracle; WARP's carrier is not a choice")
expect(R.decompose(choice: "warp", vias: ["warp": "de-office"], exits: all) == Selection(exit: "de-office", road: "direct", layer: "warp"), "WARP over office")
expect(R.decompose(choice: "warp", vias: ["warp": "de-home-oracle"], exits: all) == Selection(exit: "de-home", road: "oracle", layer: "warp"), "WARP over home by Oracle")
expect(R.decompose(choice: "de-home", vias: ["de-home": "de-office"], exits: all) == Selection(exit: "de-home", road: "via:de-office"), "home inside office")
expect(R.decompose(choice: "warp", vias: [:], exits: all) == Selection(exit: nil, layer: "warp"), "WARP on its own")
expect(R.decompose(choice: "none", vias: [:], exits: all) == Selection(exit: nil), "off")
expect(R.decompose(choice: "gone", vias: [:], exits: all) == Selection(exit: nil), "unknown choice is off")

// compose: each control changes one thing, and the carrying table is whole
expect(R.compose(Selection(exit: "de-home", road: "oracle"), exits: all) == R.Plan(choice: "de-home-oracle", vias: [:]), "road picks the copy; old WARP carrier dropped")
expect(R.compose(Selection(exit: "de-home", road: "direct"), exits: all) == R.Plan(choice: "de-home", vias: [:]), "straight")
expect(R.compose(Selection(exit: "de-home", road: "via:de-office"), exits: all) == R.Plan(choice: "de-home", vias: ["de-home": "de-office"]), "home carried by office")
expect(R.compose(Selection(exit: "de-office", road: "oracle"), exits: all) == nil, "no such relay: refused, not silently straight")
expect(R.compose(Selection(exit: "de-home", road: "via:de-office", layer: "warp"), exits: all) == nil, "WARP on a tunnel road: refused")
expect(R.compose(Selection(exit: "de-home", road: "oracle", layer: "warp"), exits: all) == R.Plan(choice: "warp", vias: ["warp": "de-home-oracle"]), "WARP rides the chosen exit and road")
expect(R.compose(Selection(exit: nil), exits: all) == R.Plan(choice: "none", vias: [:]), "off")
expect(R.compose(Selection(exit: nil, layer: "warp"), exits: all) == R.Plan(choice: "warp", vias: [:]), "WARP on its own")
expect(R.compose(Selection(exit: "de-home", layer: "warp"), exits: ["de-home"]) == nil, "a layer that isn't set up: refused, not silently dropped")

// round trip for every allowed combination; the refused ones are exactly WARP on a tunnel road
let layered = three + ["layer-mullvad"]
for e in R.destinations(layered) { for r in R.roads(e, exits: layered) { for w in [nil, "warp", "layer-mullvad"] as [String?] {
    let s = Selection(exit: e, road: r, layer: w)
    guard let c = R.compose(s, exits: layered) else {
        expect(w != nil && R.carrier(r) != nil, "only WARP on a tunnel road is refused: \(e) \(r) \(w ?? "off")"); continue
    }
    expect(R.decompose(choice: c.choice, vias: c.vias, exits: layered) == s, "round trip \(e) \(r) \(w ?? "off")")
    expect(c.vias.values.allSatisfy { c.vias[$0] == nil }, "one level only: \(e) \(r) \(w ?? "off")")
} } }

// measurement keys match PacketPolicy.routeKey's shape
expect(R.qualityKey(exit: "de-home", road: "via:de-office", exits: all) == "de-home>de-office", "tunnel key")
expect(R.qualityKey(exit: "de-home", road: "oracle", exits: all) == "de-home-oracle", "relay key")
expect(R.qualityKey(exit: "de-home", road: "direct", exits: all) == "de-home", "straight key")

// remembered road per exit
expect(R.road(for: "de-home", remembered: ["de-home": "oracle"], exits: all) == "oracle", "home remembers Oracle")
expect(R.road(for: "de-office", remembered: ["de-office": "oracle"], exits: all) == "direct", "a road that's gone")
expect(R.road(for: "de-office", remembered: [:], exits: all) == "direct", "default straight")
expect(R.road(for: "de-home", remembered: ["de-home": "via:de-office"], exits: all) == "via:de-office", "remembers a tunnel road")
expect(R.road(for: "de-home", remembered: ["de-home": "via:de-gone"], exits: all) == "direct", "carrier removed")

// journey
expect(R.stations(Selection(exit: "de-home", road: "oracle", layer: "warp")) == ["here", "road:oracle", "exit:de-home", "layer:warp", "site"], "full journey")
expect(R.stations(Selection(exit: "de-office")) == ["here", "exit:de-office", "site"], "short journey")
expect(R.stations(Selection(exit: "de-home", road: "via:de-office")) == ["here", "carrier:de-office", "exit:de-home", "site"], "carried journey")

// layer registry
let reg = all + ["layer-mullvad", "warp-jp", "layer-"]
expect(R.layers(reg) == ["warp", "warp-jp", "layer-mullvad"], "layers: WARP first, bare prefix is not a layer")
expect(R.destinations(reg) == ["de-home", "de-office", "layer-"], "layers never show as exits")
expect(R.layerLabel("warp") == "WARP" && R.layerLabel("warp-jp") == "WARP jp" && R.layerLabel("layer-mullvad") == "mullvad", "labels")
expect(R.resolve(layer: "mullvad", exits: reg) == "layer-mullvad", "short name")
expect(R.resolve(layer: "WARP", exits: reg) == "warp", "by label")
expect(R.resolve(layer: "proton", exits: reg) == nil, "unknown layer")
expect(R.block(layer: "layer-mullvad", exit: "de-home", road: "via:de-office", exits: reg) == .layerOnTunnel, "any layer refused on a tunnel road")
expect(R.block(layer: "layer-proton", exit: "de-home", road: "direct", exits: reg) == .noSuchLayer, "missing layer")
expect(R.block(layer: nil, exit: "de-home", road: "via:de-office", exits: reg) == nil, "off is always fine")
expect(R.compose(Selection(exit: "de-home", road: "oracle", layer: "layer-mullvad"), exits: reg) == R.Plan(choice: "layer-mullvad", vias: ["layer-mullvad": "de-home-oracle"]), "another layer rides the same way")
expect(R.decompose(choice: "layer-mullvad", vias: ["layer-mullvad": "de-home", "warp": "de-office"], exits: reg) == Selection(exit: "de-home", layer: "layer-mullvad"), "decompose another layer")
expect(R.qualityKey(exit: "de-home", road: "oracle", layer: "warp", exits: reg) == "warp>de-home-oracle", "quality per exit, road and layer")
expect(R.qualityKey(exit: "de-home", road: "oracle", layer: "layer-mullvad", exits: reg) != R.qualityKey(exit: "de-home", road: "oracle", layer: "warp", exits: reg), "layers measured apart")

// marks: a picture per exit, from its words, or the user's own
expect(Marks.of("sg-home") == "🏯" && Marks.of("home") == "🏯", "home -> 🏯")
expect(Marks.of("de-office") == "🏢" && Marks.of("work") == "🏢", "office/work -> 🏢")
expect(Marks.of("vps") == "☁️" && Marks.of("jp-cloud") == "☁️", "cloud machine -> ☁️")
expect(Marks.of("tokyo") == "🏮" && Marks.of("homestead") == "🏮", "unknown -> 🏮; whole words only")
expect(Marks.of("home-oracle") == "🏯", "a relay copy keeps its exit's mark")
expect(Marks.of("home", override: "🐼") == "🐼", "the user's own wins")
expect(Marks.of("home", override: "🇸🇬") == "🇸🇬", "a flag is one picture")
expect(Marks.of("home", override: "家") == "家", "a single character works too")
expect(Marks.of("home", override: "ab") == "🏯" && Marks.of("home", override: "") == "🏯", "anything longer or empty falls back")

print(failures == 0 ? "Selection: all passed" : "Selection: \(failures) failed")
exit(failures == 0 ? 0 : 1)
