import Combine
import Foundation

/// Shared state for the node/session accordion, used identically by
/// the home screen and the terminal drawer: host directory, which
/// host is expanded (single-open), live connections for the expanded
/// and terminal hosts, and the current terminal target.
@MainActor
final class AccordionModel: ObservableObject {
    @Published private(set) var hosts: [ComputerHost] = []
    @Published private(set) var expandedHostId: String?
    @Published private(set) var terminalHostId: String?
    @Published private(set) var terminalSessionId: String?
    @Published var showTerminal = false
    @Published private(set) var isLoadingHosts = false
    @Published private(set) var errorMessage: String?
    @Published var showReenrollAlert = false
    @Published private(set) var connections: [String: HostConnection] = [:]

    private var appState: AppState?
    private var cancellables: [String: AnyCancellable] = [:]
    private var didInitialExpand = false

    func attach(appState: AppState) {
        self.appState = appState
    }

    private var credential: String? { appState?.enrollment?.credential }

    func connection(for hostId: String) -> HostConnection? {
        connections[hostId]
    }

    var terminalConnection: HostConnection? {
        terminalHostId.flatMap { connections[$0] }
    }

    var terminalHost: ComputerHost? {
        hosts.first { $0.id == terminalHostId }
    }

    /// Attention badge for a host row: live count when we hold the
    /// main connection, follow-connection count otherwise.
    func attention(for host: ComputerHost) -> Int {
        if let connection = connections[host.id] {
            return connection.attentionCount
        }
        return appState?.attention.counts[host.id] ?? 0
    }

    // MARK: Directory

    func load() async {
        guard let appState, let credential else { return }
        isLoadingHosts = true
        defer { isLoadingHosts = false }
        do {
            let result = try await appState.api.listAccountHosts(
                credential: credential)
            hosts = result.sorted(by: Self.hostOrder)
            errorMessage = nil
            if !didInitialExpand {
                didInitialExpand = true
                // Default: expand the first online non-self node.
                if let first = hosts.first(where: {
                    $0.isOnline && !$0.isSelfHost
                }) {
                    expand(first)
                }
            }
            updateAttention()
        } catch let error as APIError where error.isUnauthenticated {
            showReenrollAlert = true
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? "加载失败"
        }
    }

    /// Online remote nodes first, then offline, self last; by name
    /// within a group.
    private static func hostOrder(_ a: ComputerHost, _ b: ComputerHost) -> Bool {
        func rank(_ host: ComputerHost) -> Int {
            if host.isSelfHost { return 2 }
            return host.isOnline ? 0 : 1
        }
        if rank(a) != rank(b) { return rank(a) < rank(b) }
        return a.name.localizedCompare(b.name) == .orderedAscending
    }

    // MARK: Accordion

    func toggle(_ host: ComputerHost) {
        guard host.isOnline, !host.isSelfHost else { return }
        if expandedHostId == host.id {
            expandedHostId = nil
            pruneConnections()
            updateAttention()
        } else {
            expand(host)
        }
    }

    func expand(_ host: ComputerHost) {
        expandedHostId = host.id
        ensureConnection(host)
        pruneConnections()
        updateAttention()
    }

    // MARK: Terminal

    func openSession(host: ComputerHost, sessionId: String) {
        expandedHostId = host.id
        terminalHostId = host.id
        terminalSessionId = sessionId
        ensureConnection(host)
        showTerminal = true
        pruneConnections()
        updateAttention()
    }

    /// ✕ on the terminal: back to the home accordion, keeping the
    /// expanded node. The session keeps running on the host; the
    /// channel stays up as the expanded node's connection so its
    /// session list remains live.
    func closeTerminal() {
        showTerminal = false
        pruneConnections()
        updateAttention()
    }

    // MARK: Connections

    private func ensureConnection(_ host: ComputerHost) {
        guard connections[host.id] == nil, let credential else { return }
        let connection = HostConnection(host: host, credential: credential)
        connection.hapticsEnabled = true
        connections[host.id] = connection
        // Forward changes so rows/badges observing the model refresh
        // when a connection's state or overview moves.
        cancellables[host.id] = connection.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        Task { await connection.connect() }
    }

    /// Keep channels only for the expanded node and the terminal's
    /// node; disconnect the rest (follow connections cover badges).
    private func pruneConnections() {
        var keep: Set<String> = []
        if let expandedHostId { keep.insert(expandedHostId) }
        if showTerminal, let terminalHostId { keep.insert(terminalHostId) }
        for (id, connection) in connections where !keep.contains(id) {
            connection.disconnect()
            connections[id] = nil
            cancellables[id] = nil
        }
    }

    private func updateAttention() {
        guard let appState, let credential else { return }
        var excluding: Set<String> = []
        if let expandedHostId { excluding.insert(expandedHostId) }
        if showTerminal, let terminalHostId { excluding.insert(terminalHostId) }
        appState.attention.update(
            hosts: hosts, credential: credential, excluding: excluding)
    }
}
