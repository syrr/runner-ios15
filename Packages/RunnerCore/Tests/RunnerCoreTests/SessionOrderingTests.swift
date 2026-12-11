import XCTest
@testable import RunnerCore

final class SessionOrderingTests: XCTestCase {
    private func overview(_ json: String) throws -> Overview {
        try JSONDecoder().decode(Overview.self, from: Data(json.utf8))
    }

    func testSortsByStatusThenProjectThenTitleStoppedLast() throws {
        let overview = try overview("""
        {
          "projects": [
            {"id": "p1", "name": "beta"},
            {"id": "p2", "name": "alpha"}
          ],
          "tabs": [
            {"id": "t1", "project": "p1", "name": "Tab B",
             "panes": {"session": "s-idle-b"}, "shells": ["s-shell"]},
            {"id": "t2", "project": "p2", "name": "Tab A",
             "panes": {"session": "s-idle-a"}, "shells": []},
            {"id": "t3", "project": "p2", "name": null,
             "panes": {"session": "s-stopped"}, "shells": []}
          ],
          "missions": [
            {"id": "m1", "project": "p1", "title": "Mission",
             "state": "running",
             "members": [{"handle": "coder", "session": "s-needs", "lead": true}],
             "asks": [{"question": "q1", "from": "coder", "prompt": "?"}],
             "shells": []}
          ],
          "sessions": {
            "s-idle-b": {"kind": "chat", "title": "Idle B", "status": "idle"},
            "s-idle-a": {"kind": "chat", "title": "Idle A", "status": "idle"},
            "s-stopped": {"kind": "chat", "title": "Done", "status": "stopped"},
            "s-needs": {"kind": "agent", "title": "Asking", "status": "needsYou"},
            "s-shell": {"kind": "shell", "title": "pwsh.exe", "status": "working"},
            "s-orphan": {"kind": "chat", "title": "Orphan", "status": "error"}
          }
        }
        """)
        let ordered = overview.orderedSessions()
        XCTAssertEqual(ordered.map(\.sessionId), [
            "s-needs",   // needsYou first
            "s-shell",   // working
            "s-idle-a",  // idle, project alpha before beta
            "s-idle-b",
            "s-stopped", // stopped/error last, project alpha first
            "s-orphan",
        ])
        // Shell command name goes to the detail line, not the title.
        let shell = ordered[1]
        XCTAssertEqual(shell.title, "Shell")
        XCTAssertTrue(shell.detail.contains("pwsh.exe"))
        XCTAssertTrue(shell.detail.contains("beta"))
        XCTAssertTrue(ordered[4].isStopped)
        // needsYou session + one pending ask.
        XCTAssertEqual(overview.attentionCount, 2)
    }

    func testBadgeCountsAndUnreadIdleSortsFirst() throws {
        let overview = try overview("""
        {
          "projects": [], "tabs": [], "missions": [],
          "sessions": {
            "s-idle": {"kind": "chat", "title": "Aaa idle",
                       "status": "idle"},
            "s-unread": {"kind": "chat", "title": "Zzz unread",
                         "status": "idle", "unread": true},
            "s-needs": {"kind": "agent", "title": "Needs",
                        "status": "needsYou", "unread": true},
            "s-error": {"kind": "chat", "title": "Broke",
                        "status": "error"},
            "s-working-unread": {"kind": "agent", "title": "Busy",
                                 "status": "working", "unread": true}
          }
        }
        """)
        // Orange: needsYou + idle-unread (needsYou+unread counts
        // once; working-unread doesn't count). Red: error.
        XCTAssertEqual(overview.orangeBadgeCount, 2)
        XCTAssertEqual(overview.errorBadgeCount, 1)
        // Unread idle ahead of plain idle despite title order.
        let ordered = overview.orderedSessions().map(\.sessionId)
        XCTAssertLessThan(ordered.firstIndex(of: "s-unread")!,
                          ordered.firstIndex(of: "s-idle")!)
    }

    func testStatusPriority() {
        XCTAssertLessThan(sessionStatusPriority("needsYou"),
                          sessionStatusPriority("working"))
        XCTAssertLessThan(sessionStatusPriority("working"),
                          sessionStatusPriority("starting"))
        XCTAssertLessThan(sessionStatusPriority("starting"),
                          sessionStatusPriority("idle"))
        XCTAssertLessThan(sessionStatusPriority("idle"),
                          sessionStatusPriority("stopped"))
        XCTAssertEqual(sessionStatusPriority("error"),
                       sessionStatusPriority("stopped"))
        XCTAssertEqual(sessionStatusPriority("somethingNew"),
                       sessionStatusPriority("idle"))
    }
}
