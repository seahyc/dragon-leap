// swiftc ne/Shared/Chain.swift ne/Tests/chain_test.swift -o /tmp/chain_test && /tmp/chain_test
import Foundation

@main struct ChainTest {
    static func main() {
        var failed = 0
        func check(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAIL: \(what)") } }

        check(Chain.innerMTU(outer: 1396, configured: nil) == 1316, "inner fits inside outer")
        check(Chain.innerMTU(outer: 1396, configured: 1420) == 1316, "a configured size cannot exceed the room")
        check(Chain.innerMTU(outer: 1280, configured: nil) == 1280, "never below IPv6's minimum")
        check(Chain.covers("192.168.1.0/24", "192.168.1.1") && !Chain.covers("192.168.1.0/24", "192.168.2.1"), "covers")
        check(Chain.direct(["1.0.0.0/8", "198.51.100.0/24"], protecting: ["1.1.1.1", "203.0.113.7"]) == ["198.51.100.0/24"],
              "a direct rule never takes the resolver with it")
        check(Chain.dns(["192.168.1.1"], localPrefixes: ["192.168.1.0/24"], fallback: ["1.1.1.1"]) == ["1.1.1.1"],
              "a resolver on the local network is not used")
        check(Chain.dns(["192.168.2.1"], localPrefixes: ["192.168.1.0/24"], fallback: ["1.1.1.1"]) == ["192.168.2.1"],
              "the home resolver is used")
        check(Chain.overlaps("192.168.1.0/24", "192.168.1.78/24") && !Chain.overlaps("192.168.2.0/24", "192.168.1.78/24"), "overlaps")
        check(Chain.colliding(routes: ["192.168.1.0/24", "192.168.2.0/24"], local: ["192.168.1.78/24"]) == ["192.168.1.0/24"],
              "only the route the local network owns collides")
        let exits = ["de-home", "de-office", "warp"]
        check(Chain.refusal(exit: "de-home", through: "de-office", exits: exits, vias: [:]) == nil, "home via office")
        check(Chain.refusal(exit: "warp", through: "de-office", exits: exits, vias: ["de-home": "de-office"]) == nil, "two exits may share an outer")
        check(Chain.refusal(exit: "de-home", through: "de-home", exits: exits, vias: [:]) != nil, "not through itself")
        check(Chain.refusal(exit: "de-home", through: "nope", exits: exits, vias: [:]) != nil, "unknown exit")
        check(Chain.refusal(exit: "warp", through: "de-home", exits: exits, vias: ["de-home": "de-office"]) != nil, "no second level")
        check(Chain.refusal(exit: "de-office", through: "warp", exits: exits, vias: ["de-home": "de-office"]) != nil, "no second level, other way")

        print(failed == 0 ? "chain: all passed" : "chain: \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
