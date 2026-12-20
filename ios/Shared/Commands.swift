// What a control plane command does to the settings. Shared so the app (when the tunnel is not running)
// and the tunnel extension handle them the same way.
import Foundation

enum Commands {
    /// Applies `op` to `s`; returns what to tell the control plane, or an error text.
    static func apply(_ op: String, _ args: [String: Any], to s: inout Settings, profile: Profile?) -> (ok: Bool, result: [String: Any]) {
        switch op {
        case "up":
            s.enabled = true; s.hold = true
        case "down":
            s.enabled = false; s.hold = false
        case "mode":
            guard let m = args["mode"] as? String, ["split", "full"].contains(m) else { return (false, ["error": "mode is split or full"]) }
            s.mode = m
        case "on_demand":
            if let c = args["cellular"] as? Bool { s.cellular = c }
            if let w = args["wifi"] as? Bool { s.wifi = w }
            if args["cellular"] == nil && args["wifi"] == nil { return (false, ["error": "needs cellular and/or wifi"]) }
        case "exit":
            guard let e = args["exit"] as? String, profile?.exits[e] != nil else { return (false, ["error": "no such exit in the profile"]) }
            s.exit = e
        case "power":
            guard let p = args["power"] as? String, Power.profiles.contains(p) else { return (false, ["error": "power is saver or baseline"]) }
            s.power = p
        case "telemetry":
            guard let on = args["on"] as? Bool else { return (false, ["error": "telemetry needs on: true or false"]) }
            s.telemetry = on
        case "refresh_profile":
            break
        default:
            return (false, ["error": "unknown op \(op)"])
        }
        return (true, ["op": op])
    }
}
