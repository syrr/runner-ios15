import Foundation

@MainActor
final class AppState: ObservableObject {
    @Published var enrollment: Enrollment?

    let identity: IdentityKey
    let api = RunnerAPI()

    init() {
        identity = IdentityKey.loadOrCreate()
        if let stored = KeychainStore.get(StorageKey.enrollment),
           let data = stored.data(using: .utf8) {
            enrollment = try? JSONDecoder().decode(Enrollment.self, from: data)
        }
    }

    func saveEnrollment(_ enrollment: Enrollment) {
        self.enrollment = enrollment
        if let data = try? JSONEncoder().encode(enrollment) {
            KeychainStore.set(String(decoding: data, as: UTF8.self), for: StorageKey.enrollment)
        }
    }

    /// Clears the credential but keeps the identity key, so re-enrolling
    /// reuses the same fingerprint.
    func clearEnrollment() {
        enrollment = nil
        KeychainStore.delete(StorageKey.enrollment)
    }

    func signOut() async {
        if let credential = enrollment?.credential {
            try? await api.signOut(credential: credential)
        }
        clearEnrollment()
    }
}
