import Combine
import Foundation

@MainActor
final class AppState: ObservableObject {
    @Published var enrollment: Enrollment?
    /// Whether the /relay/host presence connection is up (hub shows
    /// this device online exactly while it is).
    @Published private(set) var presenceConnected = false

    let identity: IdentityKey
    let api = RunnerAPI()
    let presence = HostPresenceService()
    /// Shared host channels: accordion main + attention follows
    /// are the same objects, promoted/demoted in place.
    let pool = ConnectionPool()
    /// Follow claims badging hosts that need the person.
    let attention: AttentionMonitor
    /// Local notifications on cross-node session transitions.
    let notifier = SessionNotifier()
    private var cancellables: Set<AnyCancellable> = []

    init() {
        attention = AttentionMonitor(pool: pool, notifier: notifier)
        identity = IdentityKey.loadOrCreate()
        if let stored = KeychainStore.get(StorageKey.enrollment),
           let data = stored.data(using: .utf8) {
            enrollment = try? JSONDecoder().decode(Enrollment.self, from: data)
        }
        presence.$connected
            .sink { [weak self] in self?.presenceConnected = $0 }
            .store(in: &cancellables)
        if let credential = enrollment?.credential {
            presence.start(credential: credential)
        }
    }

    func saveEnrollment(_ enrollment: Enrollment) {
        self.enrollment = enrollment
        if let data = try? JSONEncoder().encode(enrollment) {
            KeychainStore.set(String(decoding: data, as: UTF8.self), for: StorageKey.enrollment)
        }
        presence.start(credential: enrollment.credential)
    }

    /// Clears the credential but keeps the identity key, so re-enrolling
    /// reuses the same fingerprint.
    func clearEnrollment() {
        attention.stopAll()
        presence.stop()
        enrollment = nil
        KeychainStore.delete(StorageKey.enrollment)
    }

    func signOut() async {
        presence.stop()
        if let credential = enrollment?.credential {
            try? await api.signOut(credential: credential)
        }
        clearEnrollment()
    }
}
