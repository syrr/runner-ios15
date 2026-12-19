import Combine
import Foundation
import RunnerCore

/// Node-row badge counts for one host.
struct HostBadges: Equatable {
    var orange = 0  // needsYou + idle-unread + mission asks
    var red = 0     // error sessions
    static let zero = HostBadges()
}

/// Shared pool of host channels. The accordion's main connection
/// (expanded / terminal node) and the attention monitor's follow
/// connections are the *same* HostConnection objects, promoted and
/// demoted in place — switching the expanded node between two
/// followed hosts costs zero new handshakes. A connection lives
/// while either side claims it; unclaimed ones disconnect.
@MainActor
final class ConnectionPool: ObservableObject {
    private var connections: [String: HostConnection] = [:]
    private var cancellables: [String: AnyCancellable] = [:]
    private var claims = ConnectionClaims()

    func connection(for hostId: String) -> HostConnection? {
        connections[hostId]
    }

    /// Get or create the channel for a host and make sure it's
    /// connecting. `main` promotes (haptics on, 60s reconnect cap);
    /// follow-only demotes (haptics off, 5min reconnect cap).
    @discardableResult
    func acquire(host: ComputerHost, credential: String,
                 main: Bool) -> HostConnection {
        // Claim first: a following setFollowClaims/setMainClaims
        // reconcile prunes unclaimed channels, and the caller may
        // not have synced this side's claim set yet.
        claims.acquire(host.id, main: main)
        let connection: HostConnection
        if let existing = connections[host.id] {
            connection = existing
        } else {
            connection = HostConnection(host: host, credential: credential)
            connections[host.id] = connection
            // Forward changes so observers refresh on state/overview.
            cancellables[host.id] = connection.objectWillChange
                .sink { [weak self] _ in self?.objectWillChange.send() }
        }
        let isMain = claims.isMain(host.id)
        let wasFollow = connection.isFollow
        connection.isFollow = !isMain
        connection.hapticsEnabled = isMain
        if isMain && wasFollow {
            // Promoted out of a long follow backoff: retry now
            // instead of waiting it out.
            connection.resumeIfDead()
        } else {
            Task { await connection.connect() }
        }
        return connection
    }

    /// Accordion side: hosts that must keep a main connection
    /// (expanded node, terminal node).
    func setMainClaims(_ ids: Set<String>) {
        claims.setMain(ids)
        refreshRoles()
        prune()
    }

    /// Attention side: hosts that must keep a follow connection.
    func setFollowClaims(_ ids: Set<String>) {
        claims.setFollow(ids)
        refreshRoles()
        prune()
    }

    /// Foreground / pull-to-refresh: revive only connections that
    /// actually died (closed/failed, or sitting in reconnect
    /// backoff after the socket dropped). Live ones are untouched,
    /// so returning to the app doesn't rebuild every channel.
    func resumeDead() {
        for (id, connection) in connections
        where claims.keep.contains(id) {
            connection.resumeIfDead()
        }
    }

    /// Current overview of every live channel (main + follows),
    /// for cross-node status consumers like the notifier.
    func overviewSnapshots() -> [(ComputerHost, Overview)] {
        connections.values.compactMap { connection in
            connection.overview.map { (connection.host, $0) }
        }
    }

    /// Sign-out: drop everything.
    func disconnectAll() {
        for connection in connections.values { connection.disconnect() }
        connections = [:]
        cancellables = [:]
        claims.removeAll()
    }

    private func refreshRoles() {
        for (id, connection) in connections {
            let isMain = claims.isMain(id)
            connection.isFollow = !isMain
            connection.hapticsEnabled = isMain
        }
    }

    private func prune() {
        let keep = claims.keep
        for (id, connection) in connections where !keep.contains(id) {
            connection.disconnect()
            connections[id] = nil
            cancellables[id] = nil
        }
    }
}
