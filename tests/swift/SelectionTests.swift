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
expect(R.roads("de-home", exits: all) == ["direct", "oracle"], "home: straight or via Oracle")
expect(R.roads("de-office", exits: all) == ["direct"], "office: straight only")

// decompose what runs today
expect(R.decompose(choice: "de-home-oracle", vias: ["warp": "de-office"], exits: all) == Selection(exit: "de-home", road: "oracle", warp: false), "home by Oracle; WARP's carrier is not a choice")
expect(R.decompose(choice: "warp", vias: ["warp": "de-office"], exits: all) == Selection(exit: "de-office", road: "direct", warp: true), "WARP over office")
expect(R.decompose(choice: "warp", vias: ["warp": "de-home-oracle"], exits: all) == Selection(exit: "de-home", road: "oracle", warp: true), "WARP over home by Oracle")
expect(R.decompose(choice: "warp", vias: [:], exits: all) == Selection(exit: nil, warp: true), "WARP on its own")
expect(R.decompose(choice: "none", vias: [:], exits: all) == Selection(exit: nil), "off")
expect(R.decompose(choice: "gone", vias: [:], exits: all) == Selection(exit: nil), "unknown choice is off")

// compose: each control changes one thing
expect(R.compose(Selection(exit: "de-home", road: "oracle"), exits: all) == ("de-home-oracle", nil), "road picks the copy")
expect(R.compose(Selection(exit: "de-home", road: "direct"), exits: all) == ("de-home", nil), "straight")
expect(R.compose(Selection(exit: "de-office", road: "oracle"), exits: all) == ("de-office", nil), "no copy: straight")
expect(R.compose(Selection(exit: "de-home", road: "oracle", warp: true), exits: all) == ("warp", "de-home-oracle"), "WARP rides the chosen exit and road")
expect(R.compose(Selection(exit: nil), exits: all) == ("none", nil), "off")
expect(R.compose(Selection(exit: "de-home", warp: true), exits: ["de-home"]) == ("de-home", nil), "no WARP configured: just the exit")

// round trip for every combination
for e in R.destinations(all) { for r in R.roads(e, exits: all) { for w in [false, true] {
    let s = Selection(exit: e, road: r, warp: w)
    let c = R.compose(s, exits: all)
    var v = ["warp": "de-office"]; if let carrier = c.carrier { v["warp"] = carrier }
    expect(R.decompose(choice: c.choice, vias: v, exits: all) == s, "round trip \(e) \(r) \(w)")
} } }

// remembered road per exit
expect(R.road(for: "de-home", remembered: ["de-home": "oracle"], exits: all) == "oracle", "home remembers Oracle")
expect(R.road(for: "de-office", remembered: ["de-office": "oracle"], exits: all) == "direct", "a road that's gone")
expect(R.road(for: "de-office", remembered: [:], exits: all) == "direct", "default straight")

// journey
expect(R.stations(Selection(exit: "de-home", road: "oracle", warp: true)) == ["here", "road:oracle", "exit:de-home", "warp", "site"], "full journey")
expect(R.stations(Selection(exit: "de-office")) == ["here", "exit:de-office", "site"], "short journey")

print(failures == 0 ? "Selection: all passed" : "Selection: \(failures) failed")
exit(failures == 0 ? 0 : 1)
