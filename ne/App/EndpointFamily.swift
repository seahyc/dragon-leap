// IPv4 or IPv6 to an exit's front door. An exit may have a second, IPv6 endpoint (home6.example.com:51820).
// On a network with real IPv6 the road there can differ from the IPv4 one (a different carrier
// route out of a country, no carrier NAT), so the app tries it first and falls back to IPv4 when no
// handshake arrives. A failure is remembered for this network for a day, so it isn't retried on
// every connect.
import Foundation

enum EndpointFamily {
    /// How long a failed IPv6 try keeps this network on IPv4.
    static let failureMemory: TimeInterval = 24 * 3600
    /// No handshake this long after connecting over IPv6: fall back to IPv4.
    static let handshakeGrace: TimeInterval = 8

    /// Use the IPv6 endpoint? Only when the exit has one, the Mac's network has a global IPv6 route,
    /// and IPv6 hasn't failed for this exit on this network within the last day.
    static func useIPv6(endpoint6: String?, hasGlobalIPv6: Bool, failedAt: Double?, now: Double) -> Bool {
        guard let e = endpoint6, !e.isEmpty, hasGlobalIPv6 else { return false }
        if let failedAt, now - failedAt < failureMemory { return false }
        return true
    }

    /// Should a connected IPv6 tunnel give up and fall back? `connectedFor` seconds since it came up,
    /// `handshakeAge` seconds since the last handshake (nil: none yet).
    static func shouldFallBack(connectedFor: TimeInterval, handshakeAge: TimeInterval?) -> Bool {
        guard connectedFor >= handshakeGrace else { return false }
        guard let age = handshakeAge else { return true }
        return age > 180
    }

    /// The IPv6 endpoint an exit file names, from a comment line `# Endpoint6 = host:port`
    /// (a comment, so wg-quick and other WireGuard apps ignore it).
    static func endpoint6(fromFile text: String) -> String? {
        for raw in text.split(separator: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("#") else { continue }
            line = String(line.drop(while: { $0 == "#" })).trimmingCharacters(in: .whitespaces)
            let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0].lowercased() == "endpoint6", !kv[1].isEmpty { return kv[1] }
        }
        return nil
    }

    /// Is a textual address global unicast IPv6 (2000::/3)? Excludes link-local, ULA, loopback.
    static func isGlobalIPv6(_ address: String) -> Bool {
        let a = address.split(separator: "%").first.map(String.init) ?? address
        var buf = in6_addr()
        guard inet_pton(AF_INET6, a, &buf) == 1 else { return false }
        let first = withUnsafeBytes(of: &buf) { $0[0] }
        return first & 0xE0 == 0x20
    }

    /// Does this interface have a global IPv6 address and an IPv6 default route? (Blocking: runs `route`.)
    static func hasGlobalIPv6(interface: String) -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return false }
        defer { freeifaddrs(head) }
        var global = false
        var p = head
        while let ifa = p {
            defer { p = ifa.pointee.ifa_next }
            guard String(cString: ifa.pointee.ifa_name) == interface, let sa = ifa.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
               isGlobalIPv6(String(cString: host)) { global = true; break }
        }
        guard global else { return false }
        // A global address without a default route (some captive networks) is no use.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        task.arguments = ["-rn", "-f", "inet6"]
        let pipe = Pipe(); task.standardOutput = pipe; task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        task.waitUntilExit()
        return hasDefaultRoute(netstat: out, interface: interface)
    }

    /// From `netstat -rn -f inet6`: a `default` route out of `interface`.
    static func hasDefaultRoute(netstat: String, interface: String) -> Bool {
        netstat.split(separator: "\n").contains { line in
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            // Destination Gateway Flags Netif [Expire]
            return f.count >= 4 && f[0] == "default" && f[3] == interface
        }
    }
}
