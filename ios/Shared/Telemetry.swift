// What the phone reports about its own cost, so battery work is measured, not guessed. No personal data:
// no network names, addresses or places; only counters, the battery and the phone's power state.
// The owner turns it off with `dragonctl --device NAME telemetry off`.
import Foundation

struct Telemetry: Codable, Equatable {
    var since: Int = Int(Date().timeIntervalSince1970)   // when these counters started
    var battery: Double?          // 0...1; nil when iOS does not say
    var charging: String?         // unplugged, charging, full
    var lowPower = false
    var thermal = "nominal"       // nominal, fair, serious, critical
    var seconds: [String: Int] = [:]   // time per "<network>.<up|parked>", e.g. "cellular.parked"
    var polls = 0                 // control plane requests sent by the long poll
    var wakes = 0                 // polls answered early because something arrived (a command or a profile)
    var pokes = 0                 // polls cut short to send changed status
    var failures = 0              // polls that failed (no network, the control plane down)
    var controlBytes = 0          // bytes the control channel sent and received (bodies only)
    var tunnelRx = 0              // WireGuard bytes received, all sessions
    var tunnelTx = 0
    var cpuS = 0.0                // the tunnel extension's CPU time, all runs
    var appCpuS = 0.0             // the app's CPU time, as of when it last went to the background
}

enum ProcessCPU {
    /// This process's user + system CPU time, in seconds.
    static func seconds() -> Double {
        var u = rusage()
        guard getrusage(RUSAGE_SELF, &u) == 0 else { return 0 }
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(u.ru_utime) + s(u.ru_stime)
    }
}

/// Keeps the counters across runs of the extension: everything adds up from `since`.
struct Meter {
    var t = Telemetry()
    private var key = ""             // what is being timed now: "<network>.<up|parked>"
    private var keyStart = Date()
    private var cpuBase = 0.0        // CPU of earlier runs
    private var rxBase = 0, txBase = 0, rxLast = 0, txLast = 0

    init() {
        if let saved: Telemetry = Vault.getJSON("telemetry") { t = saved }
        cpuBase = t.cpuS
        rxBase = t.tunnelRx; txBase = t.tunnelTx
    }

    /// The tunnel's state or network changed: close the running interval and start a new one.
    mutating func mark(net: NetType, carrying: Bool) {
        let k = "\(net.rawValue).\(carrying ? "up" : "parked")"
        guard k != key else { return }
        flush()
        key = k
    }

    mutating func flush() {
        let now = Date()
        if !key.isEmpty { t.seconds[key, default: 0] += Int(now.timeIntervalSince(keyStart).rounded()) }
        keyStart = now
    }

    /// WireGuard counters of the running session; a new session starts from zero.
    mutating func tunnel(rx: Int, tx: Int) {
        if rx < rxLast || tx < txLast { rxBase += rxLast; txBase += txLast }
        rxLast = rx; txLast = tx
        t.tunnelRx = rxBase + rx; t.tunnelTx = txBase + tx
    }

    mutating func tunnelStopped() { rxBase += rxLast; txBase += txLast; rxLast = 0; txLast = 0 }

    /// Fill in the moment-to-moment values and save.
    mutating func snapshot(battery: Double?, charging: String?) -> Telemetry {
        flush()
        t.cpuS = cpuBase + ProcessCPU.seconds()
        t.battery = battery; t.charging = charging
        t.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        t.thermal = ["nominal", "fair", "serious", "critical"][min(3, ProcessInfo.processInfo.thermalState.rawValue)]
        if let app: AppCPU = Vault.getJSON("app-cpu") { t.appCpuS = app.total }
        Vault.setJSON("telemetry", t)
        return t
    }
}

/// The app's CPU time, kept by the app when it goes to the background (each launch adds its own).
struct AppCPU: Codable { var total = 0.0; var launchBase = 0.0 }
