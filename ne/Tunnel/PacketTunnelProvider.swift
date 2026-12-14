// One WireGuard tunnel, configured by the wg-quick text the app put in providerConfiguration.
// No failover and no exit choice here: the app decides which exit runs (the user's choice).
import Foundation
import NetworkExtension
import WireGuardKit
import os

enum TunnelError: LocalizedError {
    case noConfiguration
    case badConfiguration(String)
    case adapter(String)

    var errorDescription: String? {
        switch self {
        case .noConfiguration: return "This exit has no WireGuard configuration."
        case .badConfiguration(let why): return "The exit's WireGuard configuration is invalid: \(why)"
        case .adapter(let why): return "WireGuard did not start: \(why)"
        }
    }
}

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let log = Logger(subsystem: DragonLeap.tunnelBundleID, category: "tunnel")

    private lazy var adapter: WireGuardAdapter = {
        WireGuardAdapter(with: self) { [log] _, message in
            log.info("\(message, privacy: .public)")
        }
    }()

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let provider = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        guard let text = provider?[DragonLeap.wgQuickKey] as? String else {
            completionHandler(TunnelError.noConfiguration)
            return
        }
        let name = provider?[DragonLeap.exitNameKey] as? String
        let config: TunnelConfiguration
        do {
            config = try TunnelConfiguration(fromWgQuickConfig: text, called: name)
        } catch {
            completionHandler(TunnelError.badConfiguration("\(error)"))
            return
        }
        log.info("starting exit \(name ?? "?", privacy: .public)")
        let run: TunnelConfiguration
        do {
            run = try through(provider?[DragonLeap.viaKey] as? String, config)
        } catch {
            completionHandler(error)
            return
        }
        adapter.start(tunnelConfiguration: run) { error in
            completionHandler(error.map { TunnelError.adapter("\($0)") })
        }
    }

    /// Addresses no direct rule may take out of the tunnel (set when going through another tunnel).
    private var protected: [String] = []

    /// Without an outer tunnel: `config` as it is. With one: hand the outer tunnel to the WireGuard
    /// bridge, and return the inner tunnel adjusted to run inside it. Anything wrong fails the start:
    /// an exit that should be wrapped never runs bare.
    private func through(_ outerText: String?, _ config: TunnelConfiguration) throws -> TunnelConfiguration {
        protected = []
        guard let outerText else {
            _ = wgSetVia("", "", 0)
            return config
        }
        func bad(_ why: String) -> TunnelError { .badConfiguration("outer tunnel: \(why)") }
        guard let outer = try? TunnelConfiguration(fromWgQuickConfig: outerText, called: "outer"),
              let gateway = outer.peers.first, let gatewayAt = gateway.endpoint.flatMap(Self.resolveV4),
              config.peers.count == 1, var peer = config.peers.first, let innerAt = peer.endpoint.flatMap(Self.resolveV4),
              let innerEndpoint = Endpoint(from: "\(innerAt.ip):\(innerAt.port)")
        else { throw bad("both exits need one peer with an IPv4 endpoint") }

        var uapi = "private_key=\(outer.interface.privateKey.hexKey)\npublic_key=\(gateway.publicKey.hexKey)\n"
        if let psk = gateway.preSharedKey { uapi += "preshared_key=\(psk.hexKey)\n" }
        uapi += "endpoint=\(gatewayAt.ip):\(gatewayAt.port)\npersistent_keepalive_interval=25\n"
        uapi += "allowed_ip=\(innerAt.ip)/32\n"   // the outer tunnel carries the inner one, nothing else
        let outerMTU = outer.interface.mtu.map { Int($0) } ?? Chain.outerMTU
        let addresses = outer.interface.addresses.map { $0.stringRepresentation }.joined(separator: ",")
        guard wgSetVia(uapi, addresses, Int32(outerMTU)) == 0 else { throw bad("it has no usable IPv4 address") }

        peer.endpoint = innerEndpoint
        var iface = config.interface
        iface.mtu = UInt16(Chain.innerMTU(outer: outerMTU, configured: iface.mtu.map { Int($0) }))
        let local = Self.localPrefixes()
        let dns = Chain.dns(iface.dns.map { $0.stringRepresentation }, localPrefixes: local, fallback: DragonLeap.fallbackDNS)
        iface.dns = dns.compactMap(DNSServer.init(from:))
        protected = dns + [innerAt.ip]
        log.info("inside an outer tunnel: packets \(iface.mtu ?? 0) B, resolvers \(dns.joined(separator: " "), privacy: .public)")
        return TunnelConfiguration(name: config.name, interface: iface, peers: [peer])
    }

    private static func resolveV4(_ e: Endpoint) -> (ip: String, port: UInt16)? {
        let text = e.stringRepresentation
        guard let colon = text.lastIndex(of: ":") else { return nil }
        let host = String(text[..<colon])
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &found) == 0, let first = found else { return nil }
        defer { freeaddrinfo(found) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0,
              let port = UInt16(text[text.index(after: colon)...]) else { return nil }
        return (String(cString: buffer), port)
    }

    /// The IPv4 networks this Mac is directly on (not through a tunnel).
    private static func localPrefixes() -> [String] {
        var out: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return out }
        defer { freeifaddrs(head) }
        var p = head
        while let i = p {
            defer { p = i.pointee.ifa_next }
            let name = String(cString: i.pointee.ifa_name)
            guard let sa = i.pointee.ifa_addr, let mask = i.pointee.ifa_netmask, sa.pointee.sa_family == UInt8(AF_INET),
                  !name.hasPrefix("utun"), !name.hasPrefix("lo") else { continue }
            var a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.nonzeroBitCount }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &a, &text, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            out.append("\(String(cString: text))/\(bits)")
        }
        return out
    }

    /// IPv4 prefixes that skip the tunnel ("local traffic stays local"), from providerConfiguration.
    /// WireGuardKit builds the network settings from the peer's AllowedIPs (everything, for an exit);
    /// they pass through here on their way to the system, so the exclusions are added to them.
    private var excludedV4: [NEIPv4Route] {
        let list = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?[DragonLeap.excludeV4Key] as? [String] ?? []
        return Chain.direct(list, protecting: protected).compactMap { cidr in
            let p = cidr.split(separator: "/")
            guard p.count == 2, let bits = Int(p[1]), (1...32).contains(bits) else { return nil }
            let mask = UInt32.max << (32 - UInt32(bits))
            let m = "\(mask >> 24 & 255).\(mask >> 16 & 255).\(mask >> 8 & 255).\(mask & 255)"
            return NEIPv4Route(destinationAddress: String(p[0]), subnetMask: m)
        }
    }

    override func setTunnelNetworkSettings(_ settings: NETunnelNetworkSettings?, completionHandler: ((Error?) -> Void)? = nil) {
        if let s = settings as? NEPacketTunnelNetworkSettings, let v4 = s.ipv4Settings {
            let extra = excludedV4
            if !extra.isEmpty {
                v4.excludedRoutes = (v4.excludedRoutes ?? []) + extra
                log.info("local traffic stays local: \(extra.count) prefixes skip the tunnel")
            }
        }
        super.setTunnelNetworkSettings(settings, completionHandler: completionHandler)
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        log.info("stopping (reason \(reason.rawValue))")
        adapter.stop { _ in completionHandler() }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard messageData.first == DragonLeap.runtimeConfigMessage else {
            completionHandler?(nil)
            return
        }
        adapter.getRuntimeConfiguration { completionHandler?($0?.data(using: .utf8)) }
    }
}
