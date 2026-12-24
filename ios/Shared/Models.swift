// Data the control plane hands the phone, and what the phone keeps. Personal values (endpoints, addresses,
// routes) arrive as a profile at run time; none of them is in this repository.
import Foundation
import CryptoKit

struct ExitProfile: Codable, Equatable {
    var endpoint: String            // host:port of the WireGuard server
    var serverPublicKey: String
    var address: String             // this phone's tunnel address, e.g. 192.0.2.3/32
    var dns: [String] = []          // used in full mode only: in split mode DNS stays where it is
    var mtu: Int?
}

struct Profile: Codable, Equatable {
    var exits: [String: ExitProfile]
    var exit: String?               // the default exit
    var splitRoutes: [String]       // what split mode sends through the tunnel
}

struct ControlConfig: Codable, Equatable {
    var url: String                 // base URL of the control plane
    var deviceId: String
    var name: String
}

/// The phone's WireGuard identity. The private key is made here, on the phone, and never leaves the keychain.
enum WGIdentity {
    static let account = "wg-private-key"

    static func privateKey() -> Curve25519.KeyAgreement.PrivateKey {
        if let d = Vault.get(account), let k = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: d) { return k }
        let k = Curve25519.KeyAgreement.PrivateKey()
        Vault.set(account, k.rawRepresentation)
        return k
    }
    static var publicKeyBase64: String { privateKey().publicKey.rawRepresentation.base64EncodedString() }
    static var privateKeyBase64: String { privateKey().rawRepresentation.base64EncodedString() }
    static func rotate() { Vault.delete(account) }
}

enum WgText {
    /// The wg-quick text for one exit. The private key is read from the keychain here, at the moment of use.
    /// `keepalive`: seconds between WireGuard keepalives, 0 for none (Shared/Power.swift picks it).
    static func make(exit: ExitProfile, mode: String, routes: [String], keepalive: Int = 25) -> String {
        var t = "[Interface]\nPrivateKey = \(WGIdentity.privateKeyBase64)\nAddress = \(exit.address)\n"
        if mode == "full", !exit.dns.isEmpty { t += "DNS = \(exit.dns.joined(separator: ", "))\n" }
        t += "MTU = \(exit.mtu ?? 1280)\n"
        t += "\n[Peer]\nPublicKey = \(exit.serverPublicKey)\nEndpoint = \(exit.endpoint)\nAllowedIPs = \(routes.joined(separator: ", "))\n"
        if keepalive > 0 { t += "PersistentKeepalive = \(keepalive)\n" }
        return t
    }
}

/// What the phone reports. Free-form on the wire (the control plane stores it as is).
struct Status: Codable {
    var state: String               // "up", "idle" (ready, nothing to send), "connecting", "parked"
    var engaged: Bool
    var mode: String
    var exit: String?
    var network: String             // cellular, wifi, none
    var parkReason: String?
    var routes: [String] = []
    var enabled: Bool
    var onDemand: [String: Bool]
    var hold: Bool
    var handshakeAgeS: Int?
    var rxBytes: Int?
    var txBytes: Int?
    var profileRev: Int
    var app: String
    var updated: Int
    var power: String?              // "saver" or "baseline"
    var telemetry: Telemetry?       // nil when the owner turned telemetry off
}
