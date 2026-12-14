// Tests for ne/App/PacketPolicy.swift. Run: tests/swift/run.sh (macOS, needs swiftc).
import Foundation

var failures = 0
func expect(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { failures += 1; print("FAIL line \(line): \(what)") }
}

typealias P = PacketPolicy

// room: road minus WireGuard's wrapping, between 1280 and 1420
expect(P.room(road: 1500) == 1420, "1500 road -> 1420")
expect(P.room(road: 1476) == 1396, "1476 road (hotel uplink) -> 1396")
expect(P.room(road: 1300) == 1280, "never below 1280")

// due: full after connect and on network change; light every 10 min; 30 on a hotspot
expect(P.due(now: 105, connectedAt: 100, lastFull: nil, lastCheck: nil, networkChanged: false, metered: false) == .none, "settle 10 s")
expect(P.due(now: 111, connectedAt: 100, lastFull: nil, lastCheck: nil, networkChanged: false, metered: false) == .full, "first measure")
expect(P.due(now: 200, connectedAt: 100, lastFull: 50, lastCheck: nil, networkChanged: false, metered: false) == .full, "measured before this connection")
expect(P.due(now: 300, connectedAt: 100, lastFull: 120, lastCheck: nil, networkChanged: false, metered: false) == .none, "fresh")
expect(P.due(now: 300, connectedAt: 100, lastFull: 120, lastCheck: nil, networkChanged: true, metered: false) == .full, "new network")
expect(P.due(now: 721, connectedAt: 100, lastFull: 120, lastCheck: nil, networkChanged: false, metered: false) == .light, "10 min")
expect(P.due(now: 721, connectedAt: 100, lastFull: 120, lastCheck: 700, networkChanged: false, metered: false) == .none, "just checked")
expect(P.due(now: 721, connectedAt: 100, lastFull: 120, lastCheck: nil, networkChanged: false, metered: true) == .none, "hotspot: 30 min")
expect(P.due(now: 1921, connectedAt: 100, lastFull: 120, lastCheck: nil, networkChanged: false, metered: true) == .light, "hotspot after 30 min")

// askRoad: hourly, not when already at the ceiling
expect(P.askRoad(now: 4000, lastRoad: 100, current: 1396, metered: false), "an hour on")
expect(!P.askRoad(now: 1000, lastRoad: 100, current: 1396, metered: false), "too soon")
expect(!P.askRoad(now: 9000, lastRoad: 100, current: 1420, metered: false), "at the ceiling")

// check
expect(P.check(small: false, full: false) == .noAnswer, "exit down is not a size problem")
expect(P.check(small: true, full: false) == .tooBig, "small yes, full no")
expect(P.check(small: true, full: true) == .fits, "both")

// quiet
expect(P.quiet(bytes: 3_000, seconds: 60), "keepalives only")
expect(!P.quiet(bytes: 500_000, seconds: 60), "a page load")
expect(!P.quiet(bytes: 0, seconds: 30), "too short a window")

// growNow: never for a small gain, never early, only when quiet
expect(P.growNow(current: 1280, target: 1420, connectedFor: 300, quiet: true), "quiet, big gain")
expect(!P.growNow(current: 1280, target: 1420, connectedFor: 300, quiet: false), "busy")
expect(!P.growNow(current: 1280, target: 1420, connectedFor: 60, quiet: true), "just connected")
expect(!P.growNow(current: 1396, target: 1410, connectedFor: 300, quiet: true), "gain under 20")
expect(!P.growNow(current: 1420, target: 1396, connectedFor: 300, quiet: true), "smaller is a shrink, not a grow")
expect(!P.growNow(current: 1280, target: nil, connectedFor: 300, quiet: true), "not measured")

// metered
expect(P.metered(gateway: "172.20.10.1") && P.metered(gateway: "192.168.43.1"), "hotspots")
expect(!P.metered(gateway: "192.168.31.1") && !P.metered(gateway: nil), "Wi-Fi")

print(failures == 0 ? "PacketPolicy: all passed" : "PacketPolicy: \(failures) failed")
exit(failures == 0 ? 0 : 1)
