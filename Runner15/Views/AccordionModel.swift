import Combine
import Foundation
import UIKit

/// Shared state for the node/session accordion, used identically by
/// the home screen and the terminal drawer: host directory, which
/// host is expanded (single-open), and the current terminal
/// target. Channels themselves live in the shared ConnectionPool,
/// where the expanded/terminal node holds a main claim and other
/// paired nodes hold follow claims (same objects, promoted and
/// demoted in place — no re-handshake on node switch).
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

    private var appState: AppState?
    private var poolCancellable: AnyCancellable?
    private var didInitialExpand = false
    private var lastLoadedAt: Date?

    func attach(appState: AppState) {
        guard self.appState == nil else { return }
        self.appState = appState
        // Forward channel changes so rows/badges refresh when a
        // connection's state or overview moves.
        poolCancellable = appState.pool.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private var credential: String? { appState?.enrollment?.credential }

    func connection(for hostId: String) -> HostConnection? {
        appState?.pool.connection(for: hostId)
    }

    var terminalConnection: HostConnection? {
        terminalHostId.flatMap { connection(for: $0) }
    }

    var terminalHost: ComputerHost? {
        hosts.first { $0.id == terminalHostId }
    }

    /// Badge counts for a host row, from its pooled channel
    /// (main or follow — same object either way).
    func badges(for host: ComputerHost) -> HostBadges {
        connection(for: host.id)?.badges ?? .zero
    }

    // MARK: Directory

    /// Load the node directory. Deduped: concurrent calls collapse
    /// into the in-flight one, and returning to the home screen
    /// within 60s of the last successful load is a no-op (the
    /// directory rarely changes; pull-to-refresh forces).
    func load(force: Bool = false) async {
        guard let appState, let credential else { return }
        guard !isLoadingHosts else { return }
        if !force, let lastLoadedAt,
           Date().timeIntervalSince(lastLoadedAt) < 60 {
            return
        }
        isLoadingHosts = true
        defer { isLoadingHosts = false }
        do {
            let result = try await appState.api.listAccountHosts(
                credential: credential)
            hosts = result.sorted(by: Self.hostOrder)
            errorMessage = nil
            lastLoadedAt = Date()
            if !didInitialExpand {
                didInitialExpand = true
                // Default: expand the first online non-self node.
                if let first = hosts.first(where: {
                    $0.isOnline && !$0.isSelfHost
                }) {
                    expand(first)
                }
            }
            updateAttention(reviveDead: force)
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
            syncClaims()
            updateAttention()
        } else {
            expand(host)
        }
    }

    func expand(_ host: ComputerHost) {
        expandedHostId = host.id
        ensureConnection(host)
        syncClaims()
        updateAttention()
    }

    // MARK: Terminal

    func openSession(host: ComputerHost, sessionId: String) {
        expandedHostId = host.id
        terminalHostId = host.id
        terminalSessionId = sessionId
        let connection = ensureConnection(host)
        showTerminal = true
        syncClaims()
        updateAttention()
        // Opening clears the unread (finished-unwatched) mark.
        // Fire-and-forget: failure is silent, the status push
        // will correct the row either way.
        if let connection {
            Task {
                _ = try? await connection.request([
                    "type": "markViewed", "session": sessionId,
                ])
            }
        }
    }

    /// ✕ on the terminal: back to the home accordion, keeping the
    /// expanded node. The session keeps running on the host; the
    /// channel stays claimed as the expanded node's main
    /// connection so its session list remains live.
    func closeTerminal() {
        // No pop animation: the home list sliding in from the
        // left reads as an abrupt rightward shift.
        // performWithoutAnimation doesn't reach SwiftUI's
        // NavigationLink pop; disabling UIKit animations for
        // the state flip does.
        UIView.setAnimationsEnabled(false)
        showTerminal = false
        // Restore only after the pop would have finished:
        // restoring at 0.05s let the slide (and the keyboard
        // accessory dismissal) animate anyway, intermittently.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            UIView.setAnimationsEnabled(true)
        }
        syncClaims()
        updateAttention()
    }

    // MARK: Connections

    @discardableResult
    private func ensureConnection(_ host: ComputerHost) -> HostConnection? {
        guard let appState, let credential else { return nil }
        return appState.pool.acquire(
            host: host, credential: credential, main: true)
    }

    /// Main claims: the expanded node and the terminal's node.
    /// Everything else demotes to follow (or disconnects if the
    /// attention monitor doesn't claim it either).
    private func syncClaims() {
        var keep: Set<String> = []
        if let expandedHostId { keep.insert(expandedHostId) }
        if showTerminal, let terminalHostId { keep.insert(terminalHostId) }
        appState?.pool.setMainClaims(keep)
    }

    private func updateAttention(reviveDead: Bool = false) {
        guard let appState, let credential else { return }
        var excluding: Set<String> = []
        if let expandedHostId { excluding.insert(expandedHostId) }
        if showTerminal, let terminalHostId { excluding.insert(terminalHostId) }
        appState.attention.update(
            hosts: hosts, credential: credential, excluding: excluding,
            reviveDead: reviveDead)
    }
}
