import Combine
import Foundation

/// Background "follow" connections to paired online hosts so the
/// host list can badge nodes where a session needs the person
/// (desktop attention-dot semantics). One channel per followed
/// host; capped, foreground only — stopAll on background/sign-out.
@MainActor
final class AttentionMonitor: ObservableObject {
    /// hostId -> attention count (needsYou sessions + mission asks)
    @Published private(set) var counts: [String: Int] = [:]

    private var follows: [String: HostConnection] = [:]
    private var cancellables: [String: AnyCancellable] = [:]
    private var lastHosts: [ComputerHost] = []
    private var lastCredential: String?
    private var lastExcluding: Set<String> = []
    private let maxFollows = 8

    /// Reconcile follow connections with the current directory.
    /// `excluding` holds hosts whose main connection already
    /// tracks them (expanded accordion node, terminal node).
    func update(hosts: [ComputerHost], credential: String,
                excluding: Set<String>) {
        lastHosts = hosts
        lastCredential = credential
        lastExcluding = excluding
        let wanted = hosts.filter {
            $0.isOnline && !$0.isSelfHost && !excluding.contains($0.id)
                && PairingStore.load(for: $0) != nil
        }.prefix(maxFollows)
        let wantedIds = Set(wanted.map(\.id))

        for (id, connection) in follows where !wantedIds.contains(id) {
            connection.disconnect()
            follows[id] = nil
            cancellables[id] = nil
            counts[id] = nil
        }
        for host in wanted where follows[host.id] == nil {
            let connection = HostConnection(host: host, credential: credential)
            follows[host.id] = connection
            cancellables[host.id] = connection.$overview
                .sink { [weak self] overview in
                    self?.counts[host.id] = overview?.attentionCount ?? 0
                }
            Task { await connection.connect() }
        }
    }

    func stopAll() {
        for connection in follows.values { connection.disconnect() }
        follows = [:]
        cancellables = [:]
        counts = [:]
    }

    /// Back to foreground: re-follow whatever the directory last said.
    func resume() {
        guard let credential = lastCredential else { return }
        update(hosts: lastHosts, credential: credential,
               excluding: lastExcluding)
    }
}
