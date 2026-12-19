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
            current: ["a": snap("idle")],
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
}
