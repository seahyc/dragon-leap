// What the app and the tunnel extension share: a keychain access group (both processes are signed into it).
// Nothing secret goes anywhere else: not providerConfiguration, not UserDefaults, not logs.
import Foundation
import Security

enum DL {
    static let group = "93MG78A4J4.com.seahyc.dragonleap.ios"
    static let appBundleID = "com.seahyc.dragonleap.ios"
    static let tunnelBundleID = "com.seahyc.dragonleap.ios.tunnel"
    static let refreshTask = "com.seahyc.dragonleap.ios.refresh"
    /// App → extension messages (first byte).
    static let msgReload: UInt8 = 1      // settings or profile changed in the shared store
    static let msgStatus: UInt8 = 2      // reply with the status JSON
}

enum Vault {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "dragonleap",
         kSecAttrAccount as String: account, kSecAttrAccessGroup as String: DL.group]
    }

    static func get(_ account: String) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    @discardableResult
    static func set(_ account: String, _ data: Data) -> Bool {
        let update = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return true }
        var add = query(account)
        add[kSecValueData as String] = data
        // The extension runs while the phone is locked, so the items must open after the first unlock.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete(_ account: String) { SecItemDelete(query(account) as CFDictionary) }

    static func getJSON<T: Decodable>(_ account: String, as: T.Type = T.self) -> T? {
        get(account).flatMap { try? JSONDecoder.snake.decode(T.self, from: $0) }
    }
    static func setJSON<T: Encodable>(_ account: String, _ value: T) {
        if let d = try? JSONEncoder.snake.encode(value) { set(account, d) }
    }
}

extension JSONDecoder {
    static var snake: JSONDecoder { let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d }
}
extension JSONEncoder {
    static var snake: JSONEncoder { let e = JSONEncoder(); e.keyEncodingStrategy = .convertToSnakeCase; return e }
}
