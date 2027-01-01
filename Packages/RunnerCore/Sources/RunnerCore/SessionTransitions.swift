import Foundation

/// One session's notification-relevant state, flattened from an
/// Overview so transition detection is pure and testable.
public struct SessionSnapshot: Equatable {
    public var status: String
    public var unread: Bool
    public var title: String

    public init(status: String, unread: Bool, title: String) {
        self.status = status
        self.unread = unread
        self.title = title
    }
}

public enum SessionEventKind: Equatable {
    /// Session newly waits on the person (decision / input).
    case needsYou
    /// Session finished work (working/starting -> idle, or new
    /// unread output while idle).
    case finished
    /// Session newly errored.
    case error
    /// A mission ask (crew question) newly appeared.
    case missionAsk
}

public struct SessionEvent: Equatable {
    public var kind: SessionEventKind
    public var sessionId: String
    public var title: String

    public init(kind: SessionEventKind, sessionId: String, title: String) {
        self.kind = kind
        self.sessionId = sessionId
        self.title = title
    }
}

extension Overview {
    /// sessionId -> snapshot, titles resolved like the list.
    public func sessionSnapshots() -> [String: SessionSnapshot] {
        var titles: [String: String] = [:]
        for entry in orderedSessions() {
            titles[entry.sessionId] = entry.title
        }
        var result: [String: SessionSnapshot] = [:]
        for (id, info) in sessions {
            // Shells list as "Shell"; a notification wants the
            // command name the host titled it with.
            let title = info.kind == "shell"
                ? (info.title ?? titles[id] ?? id)
                : (titles[id] ?? info.title ?? id)
            result[id] = SessionSnapshot(
                status: info.status, unread: info.unread,
                title: title)
        }
        return result
    }

    /// Pending mission asks as id -> question text.
    public func missionAsks() -> [String: String] {
        var result: [String: String] = [:]
        for mission in missions {
            for ask in mission.asks {
                result[ask.id] = ask.question
            }
        }
        return result
    }
}

/// Events between two observations of one host. `previous == nil`
/// is the baseline (first overview after connect): no events, so
/// connecting or returning to foreground never replays history.
/// A transition that happened while the app was suspended still
/// fires on the first overview after resume, because `previous`
/// is the last state actually seen.
public func sessionTransitionEvents(
    previous: [String: SessionSnapshot]?,
    current: [String: SessionSnapshot],
    previousAsks: [String: String]?,
    currentAsks: [String: String]
) -> [SessionEvent] {
    guard let previous, let previousAsks else { return [] }
    var events: [SessionEvent] = []
    // Sorted for deterministic order (and stable tests).
    for id in current.keys.sorted() {
        guard let cur = current[id] else { continue }
        let prev = previous[id]
        if cur.status == "needsYou", prev?.status != "needsYou" {
            events.append(SessionEvent(
                kind: .needsYou, sessionId: id, title: cur.title))
        } else if cur.status == "error", prev?.status != "error" {
            events.append(SessionEvent(
                kind: .error, sessionId: id, title: cur.title))
        } else if cur.status == "idle", cur.unread {
            // Finished requires unread: a working->idle flap after
            // the session was already viewed (unread false) is
            // overview churn, not a new completion (2026-12-29
            // duplicate-notification audit, same class as qt).
            let wasWorking = prev?.status == "working"
                || prev?.status == "starting"
            let newlyUnread = prev?.unread != true
            if wasWorking || newlyUnread {
                events.append(SessionEvent(
                    kind: .finished, sessionId: id, title: cur.title))
            }
        }
    }
    for id in currentAsks.keys.sorted() where previousAsks[id] == nil {
        events.append(SessionEvent(
            kind: .missionAsk, sessionId: id,
            title: currentAsks[id] ?? id))
    }
    return events
}

/// Stateful episode latch over `sessionTransitionEvents`.
///
/// The companion wire carries only `unread: Bool` — no
/// unread-since version (upstream `companion/status.rs` flattens
/// `unread_since.is_some()`), so unlike runner-qt's local path
/// there is no version tombstone to distinguish a stale-overview
/// flap from a genuine new completion. This tracker therefore
/// latches each notified episode per host+session+kind and only
/// re-arms on sustained evidence of a new episode:
///
/// - finished: busy (working/starting) sustained >= 5s, or
///   unread false sustained >= 10min (covers a completion that
///   happened entirely while the app was suspended, where no
///   busy state was ever observed; bounds any stale-flap repeat
///   to one per 10min instead of every overview churn).
/// - needsYou / error: that status absent sustained >= 60s.
/// - missionAsk: ask absent sustained >= 5min.
///
/// Sessions disappearing from an overview do not clear latches
/// (reconnect/archive races must not replay notifications).
/// Baseline (first overview per host) latches already-attention
/// sessions without notifying, so history never replays.
public struct SessionNotificationTracker {
    private struct HostState {
        var previous: [String: SessionSnapshot]?
        var previousAsks: [String: String]?
        var latched: [String: Date] = [:]
        var busySince: [String: Date] = [:]
        var readSince: [String: Date] = [:]
        var clearSince: [String: Date] = [:]
        var askAbsentSince: [String: Date] = [:]
    }

    private var hosts: [String: HostState] = [:]

    public init() {}

    public mutating func reset() { hosts = [:] }

    private func key(_ id: String, _ kind: SessionEventKind) -> String {
        "\(id)|\(kind)"
    }

    public mutating func ingest(
        host: String,
        snapshots: [String: SessionSnapshot],
        asks: [String: String],
        now: Date
    ) -> [SessionEvent] {
        var state = hosts[host] ?? HostState()
        defer { hosts[host] = state }

        guard let previous = state.previous,
              let previousAsks = state.previousAsks else {
            for (id, snap) in snapshots {
                if snap.status == "needsYou" {
                    state.latched[key(id, .needsYou)] = now
                } else if snap.status == "error" {
                    state.latched[key(id, .error)] = now
                } else if snap.status == "idle", snap.unread {
                    state.latched[key(id, .finished)] = now
                }
            }
            for id in asks.keys {
                state.latched[key(id, .missionAsk)] = now
            }
            state.previous = snapshots
            state.previousAsks = asks
            return []
        }

        // Re-arm latches on sustained new-episode evidence.
        for (id, snap) in snapshots {
            if snap.status == "working" || snap.status == "starting" {
                if state.busySince[id] == nil {
                    state.busySince[id] = now
                }
                if let since = state.busySince[id],
                   now.timeIntervalSince(since) >= 5 {
                    state.latched.removeValue(forKey: key(id, .finished))
                }
            } else {
                // Busy may end in the same ingest that first
                // proves it was sustained (status pushes are
                // change-only): check elapsed before clearing.
                if let since = state.busySince[id],
                   now.timeIntervalSince(since) >= 5 {
                    if snap.status == "idle", !snap.unread {
                        // Busy ended already-viewed: that episode
                        // needs no notification, and a later unread
                        // flap must not replay it. Keep the latch.
                        state.latched[key(id, .finished)] = now
                    } else {
                        state.latched.removeValue(
                            forKey: key(id, .finished))
                    }
                }
                state.busySince[id] = nil
            }
            if !snap.unread {
                if state.readSince[id] == nil {
                    state.readSince[id] = now
                }
                if let since = state.readSince[id],
                   now.timeIntervalSince(since) >= 600 {
                    state.latched.removeValue(forKey: key(id, .finished))
                }
            } else {
                if let since = state.readSince[id],
                   now.timeIntervalSince(since) >= 600 {
                    state.latched.removeValue(forKey: key(id, .finished))
                }
                state.readSince[id] = nil
            }
            for (kind, status) in [(SessionEventKind.needsYou, "needsYou"),
                                   (.error, "error")] {
                let k = key(id, kind)
                if snap.status != status {
                    if state.clearSince[k] == nil {
                        state.clearSince[k] = now
                    }
                    if let since = state.clearSince[k],
                       now.timeIntervalSince(since) >= 60 {
                        state.latched.removeValue(forKey: k)
                        state.clearSince[k] = nil
                    }
                } else {
                    if let since = state.clearSince[k],
                       now.timeIntervalSince(since) >= 60 {
                        state.latched.removeValue(forKey: k)
                    }
                    state.clearSince[k] = nil
                }
            }
        }
        for k in Array(state.latched.keys) where k.hasSuffix("|missionAsk") {
            let id = String(k.dropLast("|missionAsk".count))
            if asks[id] == nil {
                if state.askAbsentSince[id] == nil {
                    state.askAbsentSince[id] = now
                }
                if let since = state.askAbsentSince[id],
                   now.timeIntervalSince(since) >= 300 {
                    state.latched.removeValue(forKey: k)
                    state.askAbsentSince[id] = nil
                }
            } else {
                if let since = state.askAbsentSince[id],
                   now.timeIntervalSince(since) >= 300 {
                    state.latched.removeValue(forKey: k)
                }
                state.askAbsentSince[id] = nil
            }
        }
        // Bound growth: drop latches for sessions/asks unseen
        // for over a day.
        state.latched = state.latched.filter {
            now.timeIntervalSince($0.value) < 86_400
        }

        let events = sessionTransitionEvents(
            previous: previous, current: snapshots,
            previousAsks: previousAsks, currentAsks: asks)
        state.previous = snapshots
        state.previousAsks = asks
        return events.filter { event in
            let k = key(event.sessionId, event.kind)
            if state.latched[k] != nil { return false }
            state.latched[k] = now
            return true
        }
    }
}
