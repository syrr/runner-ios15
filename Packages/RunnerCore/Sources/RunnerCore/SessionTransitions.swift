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
        } else if cur.status == "idle" {
            let wasWorking = prev?.status == "working"
                || prev?.status == "starting"
            let newlyUnread = cur.unread && prev?.unread != true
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
