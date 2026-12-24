// How often the phone wakes its radio. Pure rules, tested in ios/Tests/plan.
//
// A phone's cellular radio stays in a high-power state for several seconds after each exchange, so what
// costs battery is how often something is sent, not how much. Two things send on their own:
//  - the control channel: one long poll, answered at once when a command arrives, otherwise held open
//    until `pollWait` runs out and then sent again;
//  - WireGuard keepalives while the tunnel carries traffic, which keep the phone reachable from home
//    through the carrier's NAT (network address translation) but wake the radio every few seconds.
// "baseline" is how the first build behaved; "saver" holds the poll ten times longer and drops
// keepalives on cellular, where the radio is expensive. Commands still arrive at once in both.
import Foundation

enum Power {
    static let profiles = ["saver", "baseline"]

    /// Seconds the control plane may hold one poll open.
    static func pollWait(_ s: Settings, net: NetType) -> Int {
        s.power == "baseline" ? 25 : 290
    }

    /// Seconds between WireGuard keepalives, 0 for none.
    static func keepalive(_ s: Settings, net: NetType) -> Int {
        if s.power == "baseline" { return 25 }
        return net == .cellular ? 0 : 25
    }

    /// Seconds to gather status changes into one send.
    static let coalesce: Double = 2
}

/// Tells a tunnel nobody is using from one that cannot get through. WireGuard shakes hands only when it has
/// something to send, so without keepalives an old or missing handshake is normal: that is "idle". It is
/// "connecting" only when the phone has sent something and heard nothing back.
struct LinkWatch {
    static let fresh = 200                // a handshake is renewed after 2 minutes of use and dead after 3
    static let handshakeSize = 148        // bytes; a healthy tunnel's last word is a 32-byte keepalive
    private var rx = 0, tx = 0, txAnswered = 0

    /// `handshakeAge`: seconds, nil when there has been none. `rx`, `tx`: WireGuard's byte counters.
    mutating func state(handshakeAge: Int?, rx newRx: Int, tx newTx: Int) -> String {
        if newRx < rx || newTx < tx { self = LinkWatch() }      // a new session counts from zero
        if newRx > rx { txAnswered = newTx }
        rx = newRx; tx = newTx
        if let age = handshakeAge, age < Self.fresh { return "up" }
        return tx - txAnswered >= Self.handshakeSize ? "connecting" : "idle"
    }
}
