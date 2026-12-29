import XCTest
@testable import RunnerCore

final class SessionTransitionsTests: XCTestCase {
    private func snap(_ status: String, unread: Bool = false,
                      title: String = "t") -> SessionSnapshot {
        SessionSnapshot(status: status, unread: unread, title: title)
    }

    func testBaselineProducesNoEvents() {
        let events = sessionTransitionEvents(
            previous: nil,
            current: ["a": snap("needsYou"), "b": snap("error")],
            previousAsks: nil,
            currentAsks: ["q1": "选哪个？"])
        XCTAssertEqual(events, [])
    }

    func testWorkingToIdleIsFinished() {
        let events = sessionTransitionEvents(
            previous: ["a": snap("working")],
            current: ["a": snap("idle", unread: true)],
            previousAsks: [:], currentAsks: [:])
        XCTAssertEqual(events.map(\.kind), [.finished])
    }

    func testStartingToIdleIsFinished() {
        let events = sessionTransitionEvents(
            previous: ["a": snap("starting")],
            current: ["a": snap("idle", unread: true)],
            previousAsks: [:], currentAsks: [:])
        XCTAssertEqual(events.map(\.kind), [.finished])
    }

    func testNewlyUnreadIdleIsFinishedOnce() {
        let first = sessionTransitionEvents(
            previous: ["a": snap("idle")],
            current: ["a": snap("idle", unread: true)],
            previousAsks: [:], currentAsks: [:])
        XCTAssertEqual(first.map(\.kind), [.finished])
        let again = sessionTransitionEvents(
            previous: ["a": snap("idle", unread: true)],
            current: ["a": snap("idle", unread: true)],
            previousAsks: [:], currentAsks: [:])
        XCTAssertEqual(again, [])
    }

    func testWorkingToIdleAlreadyReadIsNotFinished() {
        // Viewed before the flap: unread false, so a working->idle
        // overview churn must not re-notify completion.
        let events = sessionTransitionEvents(
            previous: ["a": snap("working")],
            current: ["a": snap("idle")],
            previousAsks: [:], currentAsks: [:])
        XCTAssertEqual(events, [])
    }

    func testNeedsYouAndErrorEdgesOnly() {
        let events = sessionTransitionEvents(
            previous: ["a": snap("working"), "b": snap("working"),
                       "c": snap("needsYou")],
            current: ["a": snap("needsYou"), "b": snap("error"),
                      "c": snap("needsYou")],
            previousAsks: [:], currentAsks: [:])
        XCTAssertEqual(events.map(\.kind), [.needsYou, .error])
        XCTAssertEqual(events.map(\.sessionId), ["a", "b"])
    }

    func testNewSessionAlreadyNeedsYouNotifies() {
        let events = sessionTransitionEvents(
            previous: ["a": snap("idle")],
            current: ["a": snap("idle"), "b": snap("needsYou")],
            previousAsks: [:], currentAsks: [:])
        XCTAssertEqual(events.map(\.kind), [.needsYou])
    }

    func testMissionAskAppears() {
        let events = sessionTransitionEvents(
            previous: [:], current: [:],
            previousAsks: ["q1": "旧问题"],
            currentAsks: ["q1": "旧问题", "q2": "新问题？"])
        XCTAssertEqual(events.map(\.kind), [.missionAsk])
        XCTAssertEqual(events.first?.title, "新问题？")
    }

    func testNoChangeNoEvents() {
        let state = ["a": snap("working"), "b": snap("idle")]
        let events = sessionTransitionEvents(
            previous: state, current: state,
            previousAsks: ["q": "x"], currentAsks: ["q": "x"])
        XCTAssertEqual(events, [])
    }

    // MARK: - Episode latch (duplicate-notification guard)

    private func ingest(
        _ tracker: inout SessionNotificationTracker,
        _ snapshots: [String: SessionSnapshot],
        at seconds: TimeInterval
    ) -> [SessionEventKind] {
        tracker.ingest(
            host: "h", snapshots: snapshots, asks: [:],
            now: Date(timeIntervalSince1970: seconds)).map(\.kind)
    }

    func testViewedCompletionFlapDoesNotRenotify() {
        var tracker = SessionNotificationTracker()
        XCTAssertEqual(ingest(&tracker, ["a": snap("working")], at: 0), [])
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 10),
            [.finished])
        // Boss views it, then overview churns minutes later with
        // no new work: status and unread flap, no repeat.
        XCTAssertEqual(ingest(&tracker, ["a": snap("idle")], at: 20), [])
        XCTAssertEqual(ingest(&tracker, ["a": snap("working")], at: 120), [])
        XCTAssertEqual(ingest(&tracker, ["a": snap("idle")], at: 130), [])
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 140), [])
        XCTAssertEqual(ingest(&tracker, ["a": snap("idle")], at: 150), [])
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 400), [])
    }

    func testDisappearAndReturnDoesNotRenotify() {
        var tracker = SessionNotificationTracker()
        _ = ingest(&tracker, ["a": snap("working")], at: 0)
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 10),
            [.finished])
        XCTAssertEqual(ingest(&tracker, [:], at: 20), [])
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 30), [])
        XCTAssertEqual(ingest(&tracker, ["a": snap("needsYou")], at: 40),
                       [.needsYou])
        XCTAssertEqual(ingest(&tracker, [:], at: 50), [])
        XCTAssertEqual(ingest(&tracker, ["a": snap("needsYou")], at: 60), [])
    }

    func testGenuineNewRoundRenotifies() {
        var tracker = SessionNotificationTracker()
        _ = ingest(&tracker, ["a": snap("working")], at: 0)
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 10),
            [.finished])
        _ = ingest(&tracker, ["a": snap("idle")], at: 20)
        // Sustained busy re-arms; next completion notifies again.
        _ = ingest(&tracker, ["a": snap("working")], at: 30)
        _ = ingest(&tracker, ["a": snap("working")], at: 40)
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 50),
            [.finished])
    }

    func testBaselineAttentionDoesNotReplayOnFlap() {
        var tracker = SessionNotificationTracker()
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 0), [])
        _ = ingest(&tracker, ["a": snap("idle")], at: 10)
        XCTAssertEqual(
            ingest(&tracker, ["a": snap("idle", unread: true)], at: 20), [])
    }
}
