import CryptoKit
import Foundation

/// The device's X25519 identity key. Created once, kept in the Keychain,
/// and reused across enrollments (signing out keeps it).
struct IdentityKey {
    let privateKey: Curve25519.KeyAgreement.PrivateKey

    var publicKeyData: Data { privateKey.publicKey.rawRepresentation }

    /// SHA-256 of the 32 public-key bytes, first 10 bytes as hex in
    /// five groups of four, e.g. "5e30 fdc9 e81e 00e8 f723".
    var fingerprint: String {
        let digest = SHA256.hash(data: publicKeyData)
        let hex = digest.prefix(10).map { String(format: "%02x", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 4).map { offset -> String in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            let end = hex.index(start, offsetBy: 4)
            return String(hex[start..<end])
        }.joined(separator: " ")
    }

    static func loadOrCreate() -> IdentityKey {
        if let stored = KeychainStore.get(StorageKey.identityPrivateKey),
           let data = Data(base64Encoded: stored),
           let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data) {
            return IdentityKey(privateKey: key)
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        KeychainStore.set(key.rawRepresentation.base64EncodedString(),
                          for: StorageKey.identityPrivateKey)
        return IdentityKey(privateKey: key)
    }
}
