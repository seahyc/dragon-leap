// Talks to the control plane. Every call after enrolment is signed with the device key (see
// controlplane/server.mjs, signingText): method, path, time, a nonce and the body's hash, so a recorded
// request cannot be replayed or changed.
import Foundation
import CryptoKit

struct SyncReply {
    var commands: [Command]
    var profileRev: Int
    var profile: Profile?
}
struct Command { var id: String; var op: String; var args: [String: Any]; var by: String }

enum ControlError: LocalizedError {
    case http(Int, String)
    case bad(String)
    var errorDescription: String? {
        switch self { case .http(let c, let m): return "control plane said \(c): \(m)"; case .bad(let m): return m }
    }
}

final class ControlClient {
    let config: ControlConfig
    private let key: DeviceKey
    private let session: URLSession
    private(set) var bytes = 0           // request and response bodies, for telemetry

    init(config: ControlConfig, key: DeviceKey) {
        self.config = config
        self.key = key
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 330    // a held poll sends nothing until it is answered (Shared/Power.swift)
        c.waitsForConnectivity = false
        session = URLSession(configuration: c)
    }

    static func sha256Hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    private func signed(_ path: String, _ body: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        let raw = try JSONSerialization.data(withJSONObject: body)
        let time = Int(Date().timeIntervalSince1970)
        let nonce = (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let text = "DL1\nPOST\n\(path)\n\(time)\n\(nonce)\n\(Self.sha256Hex(raw))"
        guard let url = URL(string: config.url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path) else { throw ControlError.bad("bad control plane URL") }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.httpBody = raw
        req.setValue(config.deviceId, forHTTPHeaderField: "x-dl-device")
        req.setValue(String(time), forHTTPHeaderField: "x-dl-time")
        req.setValue(nonce, forHTTPHeaderField: "x-dl-nonce")
        req.setValue(try key.signature(text), forHTTPHeaderField: "x-dl-sig")
        bytes += raw.count
        let (obj, n) = try await Self.runCounting(session, req)
        bytes += n
        return obj
    }

    static func run(_ session: URLSession, _ req: URLRequest) async throws -> [String: Any] { try await runCounting(session, req).0 }

    static func runCounting(_ session: URLSession, _ req: URLRequest) async throws -> ([String: Any], Int) {
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard code == 200 else { throw ControlError.http(code, obj["error"] as? String ?? "") }
        return (obj, data.count)
    }

    /// Push status and pull commands in one call; with `wait` the call is held open until a command arrives.
    func sync(status: Status?, profileRev: Int, wait: Int) async throws -> SyncReply {
        var body: [String: Any] = ["profile_rev": profileRev, "wait": wait, "wg_public_key": WGIdentity.publicKeyBase64]
        if let status, let d = try? JSONEncoder.snake.encode(status), let j = try? JSONSerialization.jsonObject(with: d) { body["status"] = j }
        let r = try await signed("/v1/sync", body, timeout: TimeInterval(wait + 30))
        let cmds = (r["commands"] as? [[String: Any]] ?? []).compactMap { c -> Command? in
            guard let id = c["id"] as? String, let op = c["op"] as? String else { return nil }
            return Command(id: id, op: op, args: c["args"] as? [String: Any] ?? [:], by: c["by"] as? String ?? "?")
        }
        var profile: Profile?
        if let p = r["profile"], let d = try? JSONSerialization.data(withJSONObject: p) { profile = try? JSONDecoder.snake.decode(Profile.self, from: d) }
        return SyncReply(commands: cmds, profileRev: r["profile_rev"] as? Int ?? profileRev, profile: profile)
    }

    func ack(_ id: String, ok: Bool, result: [String: Any], status: Status?) async throws {
        var body: [String: Any] = ["id": id, "ok": ok, "result": result]
        if let status, let d = try? JSONEncoder.snake.encode(status), let j = try? JSONSerialization.jsonObject(with: d) { body["status"] = j }
        _ = try await signed("/v1/ack", body, timeout: 20)
    }

    /// First contact: the one-time code, and proof that we hold the key we are enrolling.
    static func enroll(url: String, code: String, label: String, key: DeviceKey) async throws -> ControlConfig {
        let pub = key.publicBase64
        let body: [String: Any] = ["code": code, "pubkey": pub, "sig": try key.signature("DL1-enroll\n\(code)\n\(pub)"), "label": label]
        guard let u = URL(string: url.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/enroll") else { throw ControlError.bad("bad control plane URL") }
        var req = URLRequest(url: u, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let r = try await run(URLSession(configuration: .ephemeral), req)
        guard let id = r["device"] as? String, let name = r["name"] as? String else { throw ControlError.bad("unexpected enrol reply") }
        return ControlConfig(url: url, deviceId: id, name: name)
    }
}
