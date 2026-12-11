import Foundation

/// One session flattened for list display and swipe ordering:
/// title resolved like the desktop sidebar, with its project and
/// tab/mission context carried as labels.
public struct SessionEntry: Identifiable, Equatable {
    public var sessionId: String
    public var title: String
    /// Project name, "" when the session belongs to no project.
    public var projectTitle: String
    /// Tab name or mission title, "" when unknown.
    public var groupTitle: String
    public var kind: String
    public var status: String
    public var unread: Bool
    /// Secondary line: project · group · runtime/command · cwd.
    public var detail: String

    public var id: String { sessionId }

    public var isStopped: Bool { status == "stopped" || status == "error" }
}

/// Sort priority by status: what needs the person first, stopped
/// last. Unknown statuses sort with idle (spec fallback).
public func sessionStatusPriority(_ status: String) -> Int {
    switch status {
    case "needsYou": return 0
    case "working": return 1
    case "starting": return 2
    case "stopped", "error": return 4
    default: return 3 // idle and unknown
    }
}

extension Overview {
    /// Sessions needing the person: needsYou sessions plus pending
    /// mission asks (desktop attention-dot semantics; unread output
    /// does not count). Drives the haptic, not the badge.
    public var attentionCount: Int {
        sessions.values.filter { $0.status == "needsYou" }.count
            + missions.reduce(0) { $0 + $1.asks.count }
    }

    /// Orange node badge: needsYou sessions, idle-but-unread
    /// sessions (finished while unwatched), and pending mission
    /// asks. A session counts once even if both needsYou and unread.
    public var orangeBadgeCount: Int {
        sessions.values.filter {
            $0.status == "needsYou" || ($0.status == "idle" && $0.unread)
        }.count + missions.reduce(0) { $0 + $1.asks.count }
    }

    /// Red node badge: errored sessions.
    public var errorBadgeCount: Int {
        sessions.values.filter { $0.status == "error" }.count
    }

    /// All sessions as one flat list sorted by status priority,
    /// then project title, then session title. Stopped/error
    /// sessions sink to the end.
    public func orderedSessions() -> [SessionEntry] {
        let projectNames = Dictionary(
            uniqueKeysWithValues: projects.map { ($0.id, $0.name) })
        var entries: [String: SessionEntry] = [:]

        func add(_ sessionId: String, project: String?, group: String?,
                 fallbackTitle: String?) {
            guard entries[sessionId] == nil,
                  let info = sessions[sessionId] else { return }
            let projectTitle = project.flatMap { projectNames[$0] } ?? ""
            let groupTitle = group.flatMap { $0.isEmpty ? nil : $0 } ?? ""
            let rawTitle = info.title.flatMap { $0.isEmpty ? nil : $0 }
            let title: String
            var parts: [String] = []
            if !projectTitle.isEmpty { parts.append(projectTitle) }
            if info.kind == "shell" {
                // Host titles shells by command name (pwsh.exe);
                // that belongs in the detail line, not the title.
                title = "Shell"
                if let rawTitle { parts.append(rawTitle) }
            } else {
                title = rawTitle
                    ?? fallbackTitle.flatMap { $0.isEmpty ? nil : $0 }
                    ?? sessionId
                if !groupTitle.isEmpty, groupTitle != title {
                    parts.append(groupTitle)
                }
                if let runtime = info.runtime { parts.append(runtime) }
            }
            if let cwd = info.cwd, !cwd.isEmpty { parts.append(cwd) }
            entries[sessionId] = SessionEntry(
                sessionId: sessionId,
                title: title,
                projectTitle: projectTitle,
                groupTitle: groupTitle,
                kind: info.kind,
                status: info.status,
                unread: info.unread,
                detail: parts.joined(separator: " · "))
        }

        for tab in tabs {
            for sessionId in tab.paneSessions {
                add(sessionId, project: tab.project, group: tab.name,
                    fallbackTitle: tab.name)
            }
            for sessionId in tab.shells {
                add(sessionId, project: tab.project, group: tab.name,
                    fallbackTitle: "Shell")
            }
        }
        for mission in missions {
            for member in mission.members {
                add(member.session, project: mission.project,
                    group: mission.title, fallbackTitle: "@\(member.handle)")
            }
            for sessionId in mission.shells {
                add(sessionId, project: mission.project,
                    group: mission.title, fallbackTitle: "Shell")
            }
        }
        for sessionId in sessions.keys {
            add(sessionId, project: nil, group: nil, fallbackTitle: nil)
        }

        return entries.values.sorted { a, b in
            let pa = sessionStatusPriority(a.status)
            let pb = sessionStatusPriority(b.status)
            if pa != pb { return pa < pb }
            // Unread idle sessions (finished unwatched) before
            // plain idle ones.
            if pa == 3, a.unread != b.unread { return a.unread }
            // Named projects before project-less sessions.
            let projA = a.projectTitle.isEmpty ? "\u{10FFFF}" : a.projectTitle
            let projB = b.projectTitle.isEmpty ? "\u{10FFFF}" : b.projectTitle
            let byProject = projA.localizedCompare(projB)
            if byProject != .orderedSame { return byProject == .orderedAscending }
            let byTitle = a.title.localizedCompare(b.title)
            if byTitle != .orderedSame { return byTitle == .orderedAscending }
            return a.sessionId < b.sessionId
        }
    }
}
