import Combine
import Foundation

/// "Follow" claims on paired online hosts so the host list can
/// badge nodes with sessions that need the person, finished
/// unread, or errored. Follow channels live in the shared
/// ConnectionPool — the same objects the accordion promotes to
/// main when a node expands, so switching nodes never tears a
/// channel down just to rebuild it as the other role. Capped;
/// backgrounding does not drop follows (iOS suspends them and
/// foreground return revives only the ones that died).
@MainActor
final class AttentionMonitor: ObservableObject {
    /// hostId -> badge counts from the follow connection.
    @Published private(set) var badges: [String: HostBadges] = [:]

    private let pool: ConnectionPool
    private let notifier: SessionNotifier
    private var poolCancellable: AnyCancellable?
    private var lastHosts: [ComputerHost] = []
    private var lastCredential: String?
    private var lastExcluding: Set<String> = []
    private let maxFollows = 8

    init(pool: ConnectionPool, notifier: SessionNotifier) {
        self.pool = pool
        self.notifier = notifier
        // Any channel's overview move can change badge counts
        // and may be a notify-worthy session transition.
        poolCancellable = pool.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            self.refreshBadges()
            self.notifier.scheduleIngest(pool: self.pool)
        }
    }

    /// Reconcile follow claims with the current directory.
    /// `excluding` holds hosts whose main connection already
    /// tracks them (expanded accordion node, terminal node).
    /// `reviveDead` (pull-to-refresh) cuts short follow backoffs.
    func update(hosts: [ComputerHost], credential: String,
                excluding: Set<String>, reviveDead: Bool = false) {
        lastHosts = hosts
        lastCredential = credential
        lastExcluding = excluding
        let wanted = hosts.filter {
            $0.isOnline && !$0.isSelfHost && !excluding.contains($0.id)
                && PairingStore.load(for: $0) != nil
        }.prefix(maxFollows)

        pool.setFollowClaims(Set(wanted.map(\.id)))
        for host in wanted {
            pool.acquire(host: host, credential: credential, main: false)
        }
        if reviveDead { pool.resumeDead() }
        refreshBadges()
    }

    /// Sign-out: drop follow claims and every pooled channel.
    func stopAll() {
        notifier.reset()
        pool.disconnectAll()
        badges = [:]
        lastHosts = []
        lastCredential = nil
        lastExcluding = []
    }

    /// Back to foreground: reconcile claims, then revive only the
    /// channels that actually died while suspended. Live follows
    /// keep their handshake — no full rebuild.
    func resume() {
        guard let credential = lastCredential else { return }
        update(hosts: lastHosts, credential: credential,
               excluding: lastExcluding)
        pool.resumeDead()
    }

    private func refreshBadges() {
        var next: [String: HostBadges] = [:]
        for host in lastHosts {
            if let connection = pool.connection(for: host.id) {
                next[host.id] = connection.badges
            }
        }
        if next != badges { badges = next }
    }
}
