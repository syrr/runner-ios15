import Foundation

/// Per-host pairing material: a dedicated client key for each host,
/// the pinned host identity key, kept in the Keychain keyed by the
/// host fingerprint (spec Phase 2, client trust).
struct PairedHost: Codable {
    var clientPrivateKey: Data
    var hostPublicKey: Data
    var hostName: String
    var pairedAt: Date
}

enum PairingStore {
    private static func key(for host: ComputerHost) -> String {
        let fingerprint = (host.fingerprint ?? host.id)
            .replacingOccurrences(of: " ", with: "")
        return "pairing-\(fingerprint)"
    }

    static func load(for host: ComputerHost) -> PairedHost? {
        guard let stored = KeychainStore.get(key(for: host)),
              let data = stored.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PairedHost.self, from: data)
    }

    static func save(_ pairing: PairedHost, for host: ComputerHost) {
        if let data = try? JSONEncoder().encode(pairing) {
            KeychainStore.set(
                String(decoding: data, as: UTF8.self), for: key(for: host))
        }
    }

    static func delete(for host: ComputerHost) {
        KeychainStore.delete(key(for: host))
    }
}
