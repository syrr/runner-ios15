import XCTest
@testable import RunnerCore

final class CompanionPushTests: XCTestCase {
    func testClosingPausedDecodes() {
        let data = Data(#"{"type":"closing","reason":"paused"}"#.utf8)
        guard case .push(.closing(let reason)) =
                CompanionMessage.decode(data) else {
            return XCTFail("expected closing push")
        }
        XCTAssertEqual(reason, "paused")
    }

    func testPongDecodes() {
        let data = Data(#"{"type":"pong","id":42}"#.utf8)
        guard case .pong(let id) = CompanionMessage.decode(data) else {
            return XCTFail("expected pong")
        }
        XCTAssertEqual(id, 42)
    }

    func testUnknownPushIgnored() {
        let data = Data(#"{"type":"somethingNew"}"#.utf8)
        guard case .push(.unknown(let type)) =
                CompanionMessage.decode(data) else {
            return XCTFail("expected unknown push")
        }
        XCTAssertEqual(type, "somethingNew")
    }
}
