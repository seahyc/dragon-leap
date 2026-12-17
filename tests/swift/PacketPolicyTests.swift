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

// loss by size: which sizes to sweep, when, what the curve says, what one stream can reach
expect(P.sweepSizes(current: 1396) == [200, 500, 800, 1000, 1200, 1396], "sweep sizes")
expect(P.sweepSizes(current: 1220) == [200, 500, 800, 1000, 1220], "no size too close to the one in use")
expect(P.sweepDue(small: 0, big: 2.5) && P.sweepDue(small: 2, big: 0) && !P.sweepDue(small: 0, big: 0.7), "sweep only when something is lost")
expect(P.lossShape([200: 0, 1000: 0.7, 1396: 0.7]) == .none, "under 1%: nothing")
expect(P.lossShape([200: 2.0, 800: 2.7, 1396: 2.7]) == .flat, "same at every size")
expect(P.lossShape([200: 0, 800: 1.3, 1396: 5.3]) == .grows, "big packets lose more")
expect(P.streamCeilingKBps(mtu: 1396, rttMs: 230, lossPct: 0) == nil, "no loss, no limit")
let c = P.streamCeilingKBps(mtu: 1396, rttMs: 225, lossPct: 2.5)!
expect((44...49).contains(c), "225 ms, 2.5% loss, 1396 B: about 46 KB/s, got \(c)")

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

// loss and upload are kept per route
expect(P.routeKey(exit: "warp", via: "de-office") == "warp>de-office", "WARP through the office has its own numbers")
expect(P.routeKey(exit: "de-home-oracle", via: nil) == "de-home-oracle", "a relay road is its own exit")
expect(P.routeKey(exit: "warp", via: "de-office") != P.routeKey(exit: "warp", via: "de-home"), "through home differs")
// light-check loss moves the figure without defining it
expect(P.blendLoss(old: nil, sample: 30) == 30, "first sample")
expect(P.blendLoss(old: 20, sample: 0) == 10, "half way")
// upload: daily, or sooner when loss moved 10+ points; never on a hotspot
expect(P.uploadDue(now: 1000, uploadAt: nil, lossAtUpload: nil, loss: 0, metered: false), "never measured")
expect(!P.uploadDue(now: 1000, uploadAt: nil, lossAtUpload: nil, loss: 0, metered: true), "hotspot")
expect(!P.uploadDue(now: 2000, uploadAt: 1000, lossAtUpload: 20, loss: 15, metered: false), "small change")
expect(P.uploadDue(now: 2000, uploadAt: 1000, lossAtUpload: 20, loss: 5, metered: false), "loss dropped 15 points")
expect(!P.uploadDue(now: 1300, uploadAt: 1000, lossAtUpload: 20, loss: 0, metered: false), "not within 10 min")
expect(P.uploadDue(now: 1000 + 86400, uploadAt: 1000, lossAtUpload: 0, loss: 0, metered: false), "daily")
expect(P.uploadDue(now: 2000, uploadAt: 1000, lossAtUpload: nil, loss: 0, metered: false), "old entry refreshed once")
// download: same rule as the upload, plus a one-off fill for entries measured before downloads were
expect(P.downloadMissing(uploadAt: 1000, downloadAt: nil, metered: false), "old entry gets a download")
expect(!P.downloadMissing(uploadAt: 1000, downloadAt: nil, metered: true), "not on a hotspot")
expect(!P.downloadMissing(uploadAt: 1000, downloadAt: 1000, metered: false), "already measured")
expect(!P.downloadMissing(uploadAt: nil, downloadAt: nil, metered: false), "never measured: uploadDue covers it")
// speeds for people
expect(P.rate(550) == "550 KB/s", "KB/s below 1000")
expect(P.rate(2100) == "2.1 MB/s", "MB/s with one decimal")
expect(P.rate(12400) == "12 MB/s", "whole MB/s from 10")
expect(P.rate(999) == "999 KB/s" && P.rate(1000) == "1.0 MB/s", "the boundary")
// a measurement spanning a switch or a reconnect is thrown away (14 Dec: relay filed DE Home's upload)
expect(P.sameConnection(start: ("de-home-oracle", 100), end: ("de-home-oracle", 100)), "same connection")
expect(!P.sameConnection(start: ("de-home-oracle", 100), end: ("de-home", 130)), "switched exits")
expect(!P.sameConnection(start: ("de-home-oracle", 100), end: ("de-home-oracle", 160)), "reconnected")
expect(!P.sameConnection(start: ("de-home-oracle", 100), end: ("de-home-oracle", nil)), "dropped")

print(failures == 0 ? "PacketPolicy: all passed" : "PacketPolicy: \(failures) failed")
exit(failures == 0 ? 0 : 1)
