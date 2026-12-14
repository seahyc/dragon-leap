// Names shared by the app and the tunnel extension.
import Foundation

enum DragonLeap {
    static let appGroup = "93MG78A4J4.com.seahyc.dragonleap"
    static let tunnelBundleID = "com.seahyc.dragonleap.tunnel"

    /// providerConfiguration keys
    static let wgQuickKey = "wgQuickConfig"   // the exit's wg-quick text
    static let exitNameKey = "exitName"
    static let roleKey = "role"               // "exit" (carries the internet) or "site" (home network only)
    /// IPv4 prefixes (CIDR strings) that skip the tunnel: the local country, for an exit.
    static let excludeV4Key = "excludeV4"
    /// The wg-quick text of the exit this one goes through ("DE Home via DE Office"), or absent.
    static let viaKey = "viaWgQuickConfig"

    /// Resolvers for an exit whose file names none. They are reached through the tunnel (the exit
    /// routes everything), so answers come from the far end, not the local network.
    static let fallbackDNS = ["1.1.1.1", "8.8.8.8"]

    /// App → tunnel message: reply with WireGuard's runtime config (UAPI text, includes handshake times).
    static let runtimeConfigMessage: UInt8 = 0
}
