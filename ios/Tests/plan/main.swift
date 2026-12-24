import Foundation
var failed = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) { if !ok { failed += 1; print("FAIL line \(line): \(what)") } }

let routes = ["192.168.2.0/24", "192.168.1.0/24"]
let office = ["192.168.1.78/24"]        // a LAN that happens to share the home LAN's numbers
let elsewhere = ["10.20.30.4/24"]
let cell = ["100.64.9.9/30"]
func d(_ s: Settings, _ n: NetType, _ l: [String], profile: Bool = true) -> Plan { Planner.decide(s, net: n, local: l, splitRoutes: routes, hasProfile: profile) }
var s = Settings()

check(Planner.overlaps("192.168.1.0/24", "192.168.1.78/24"), "same LAN overlaps")
check(Planner.overlaps("0.0.0.0/0", "10.0.0.1/8"), "everything overlaps anything")
check(!Planner.overlaps("192.168.2.0/24", "192.168.1.0/24"), "different /24s do not")
check(Planner.overlaps("192.168.0.0/16", "192.168.2.9/24"), "a wider net contains a narrower one")

// cellular on, Wi-Fi off (the default)
check(d(s, .cellular, cell) == .tunnel(mode: "split", routes: routes), "cellular engages with both routes")
check(d(s, .wifi, office) == .park(reason: "on-demand is off for wifi"), "Wi-Fi parks by default")
// Wi-Fi on-demand on: another network engages; a network that shares a route loses just that route
s.wifi = true
check(d(s, .wifi, elsewhere) == .tunnel(mode: "split", routes: routes), "other Wi-Fi carries both")
check(d(s, .wifi, office) == .tunnel(mode: "split", routes: ["192.168.2.0/24"]), "office keeps only the WireGuard subnet")
check(d(s, .wifi, ["192.168.2.77/24"]) == .tunnel(mode: "split", routes: ["192.168.1.0/24"]), "a LAN inside the tunnel subnet drops that route")
check(Planner.decide(s, net: .wifi, local: office, splitRoutes: ["192.168.1.0/24"], hasProfile: true) == .park(reason: "every split route collides with this network"), "nothing left parks")
// full mode never runs on a network whose subnet the profile routes
s.mode = "full"
check(d(s, .cellular, cell) == .tunnel(mode: "full", routes: ["0.0.0.0/0"]), "full on cellular")
if case .park = d(s, .wifi, office) {} else { check(false, "full mode on the home or office LAN is parked") }
check(d(s, .wifi, elsewhere) == .tunnel(mode: "full", routes: ["0.0.0.0/0"]), "full on another Wi-Fi")
// down, offline, hold, no profile
s = Settings(); s.enabled = false
check(d(s, .cellular, cell) == .park(reason: "turned down"), "down parks")
s = Settings()
check(d(s, .none, []) == .park(reason: "offline"), "offline parks")
check(d(s, .cellular, cell, profile: false) == .park(reason: "no profile yet"), "no profile parks")
s.hold = true
check(d(s, .wifi, elsewhere) == .tunnel(mode: "split", routes: routes), "up engages on Wi-Fi now")
check(d(s, .wifi, office) == .tunnel(mode: "split", routes: ["192.168.2.0/24"]), "up on the office LAN still leaves its subnet alone")
// power: baseline is the first build's behaviour; saver holds the poll longer and drops cellular keepalives
s = Settings()
check(s.power == "saver" && s.telemetry, "saver and telemetry by default")
check(Power.pollWait(s, net: .cellular) > 120 && Power.pollWait(s, net: .cellular) < 300, "saver holds the poll a few minutes, under the control plane's cap")
check(Power.keepalive(s, net: .cellular) == 0 && Power.keepalive(s, net: .wifi) == 25, "saver: no keepalive on cellular, 25 s on Wi-Fi")
s.power = "baseline"
check(Power.pollWait(s, net: .cellular) == 25 && Power.keepalive(s, net: .cellular) == 25, "baseline is the old behaviour")
// an unused tunnel is idle, not connecting; one that sends and hears nothing is connecting
var w = LinkWatch()
check(w.state(handshakeAge: nil, rx: 0, tx: 0) == "idle", "no traffic since the start is idle")
check(w.state(handshakeAge: nil, rx: 0, tx: 148) == "connecting", "a first handshake without an answer is connecting")
check(w.state(handshakeAge: 3, rx: 92, tx: 180) == "up", "answered")
check(w.state(handshakeAge: 199, rx: 5000, tx: 3000) == "up", "a fresh handshake is up")
check(w.state(handshakeAge: 200, rx: 5000, tx: 3032) == "idle", "an old handshake with nothing but the last keepalive sent is idle")
check(w.state(handshakeAge: 900, rx: 5000, tx: 3032) == "idle", "and stays idle")
check(w.state(handshakeAge: 905, rx: 5000, tx: 3180) == "connecting", "a new handshake without an answer is connecting")
check(w.state(handshakeAge: 906, rx: 5000, tx: 3180) == "connecting", "however often it is asked")
check(w.state(handshakeAge: 2, rx: 5092, tx: 3212) == "up", "and up once answered")
check(w.state(handshakeAge: nil, rx: 0, tx: 0) == "idle", "a restarted session starts again")
check(w.state(handshakeAge: nil, rx: 0, tx: 296) == "connecting", "and is judged on its own bytes")
// settings saved by an older build keep their values and pick up the new defaults
let old = Data(#"{"enabled":true,"mode":"full","cellular":false,"wifi":true,"hold":false}"#.utf8)
if let o = try? JSONDecoder().decode(Settings.self, from: old) {
    check(o.mode == "full" && !o.cellular && o.wifi && o.power == "saver" && o.telemetry, "old settings decode with new defaults")
} else { check(false, "old settings decode") }
// commands
var c = Settings()
check(Commands.apply("power", ["power": "baseline"], to: &c, profile: nil).ok && c.power == "baseline", "power command")
check(!Commands.apply("power", ["power": "turbo"], to: &c, profile: nil).ok, "power refuses nonsense")
check(Commands.apply("telemetry", ["on": false], to: &c, profile: nil).ok && !c.telemetry, "telemetry off")
print(failed == 0 ? "plan: all passed" : "plan: \(failed) failed"); exit(failed == 0 ? 0 : 1)
