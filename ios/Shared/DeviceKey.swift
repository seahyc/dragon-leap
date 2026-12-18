// The device key: ECDSA P-256 in the Secure Enclave, so the private half can sign but never be read out.
// It signs every request to the control plane. (A simulator has no Secure Enclave and gets a software key.)
import Foundation
import CryptoKit

final class DeviceKey {
    private static let account = "device-key"
    private let sign: (Data) throws -> Data
    let publicX963: Data

    init() throws {
        if let blob = Vault.get(Self.account), let tag = blob.first {
            let body = blob.dropFirst()
            if tag == 1, let k = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: Data(body)) {
                publicX963 = k.publicKey.x963Representation
                sign = { try k.signature(for: $0).rawRepresentation }
                return
            }
            if tag == 2, let k = try? P256.Signing.PrivateKey(rawRepresentation: Data(body)) {
                publicX963 = k.publicKey.x963Representation
                sign = { try k.signature(for: $0).rawRepresentation }
                return
            }
        }
        if SecureEnclave.isAvailable {
            let k = try SecureEnclave.P256.Signing.PrivateKey()
            Vault.set(Self.account, Data([1]) + k.dataRepresentation)
            publicX963 = k.publicKey.x963Representation
            sign = { try k.signature(for: $0).rawRepresentation }
        } else {
            let k = P256.Signing.PrivateKey()
            Vault.set(Self.account, Data([2]) + k.rawRepresentation)
            publicX963 = k.publicKey.x963Representation
            sign = { try k.signature(for: $0).rawRepresentation }
        }
    }

    var publicBase64: String { publicX963.base64EncodedString() }
    /// 64 bytes, r then s: the form the control plane verifies.
    func signature(_ text: String) throws -> String { try sign(Data(text.utf8)).base64EncodedString() }

    static var exists: Bool { Vault.get(account) != nil }
    static func forget() { Vault.delete(account) }
}
