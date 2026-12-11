import XCTest
@testable import RunnerCore

final class ConnectionClaimsTests: XCTestCase {
    /// Regression (0.4.3): first launch expands node A — acquire main,
    /// then the attention monitor reconciles follow claims for the
    /// other nodes. A must survive that reconcile's prune even
    /// before the main claim set is synced.
    func testAcquireMainSurvivesFollowReconcile() {
        var claims = ConnectionClaims()
        claims.acquire("A", main: true)
        claims.setFollow(["B", "C"])
        XCTAssertTrue(claims.keep.contains("A"))
        XCTAssertTrue(claims.isMain("A"))
        claims.setMain(["A"])
        XCTAssertEqual(claims.keep, ["A", "B", "C"])
    }

    /// Switching the expanded node A -> B: B is acquired as main,
    /// follows reconcile to include A (demote, not disconnect),
    /// then main claims sync to just B. Neither channel is pruned.
    func testSwitchExpandedNodeKeepsBoth() {
        var claims = ConnectionClaims()
        claims.acquire("A", main: true)
        claims.setMain(["A"])
        claims.setFollow(["B"])
        claims.acquire("B", main: false)

        claims.acquire("B", main: true)
        claims.setFollow(["A"])
        XCTAssertEqual(claims.keep, ["A", "B"])
        claims.setMain(["B"])
        XCTAssertEqual(claims.keep, ["A", "B"])
        XCTAssertTrue(claims.isMain("B"))
        XCTAssertFalse(claims.isMain("A"))
    }

    /// Collapsing the expanded node demotes it to follow instead of
    /// pruning it, as long as the attention monitor claims it.
    func testCollapseDemotesToFollow() {
        var claims = ConnectionClaims()
        claims.acquire("A", main: true)
        claims.setMain(["A"])
        claims.setMain([])
        claims.setFollow(["A", "B"])
        XCTAssertEqual(claims.keep, ["A", "B"])
        XCTAssertFalse(claims.isMain("A"))
    }

    /// A channel claimed by neither side is pruned.
    func testUnclaimedIsPruned() {
        var claims = ConnectionClaims()
        claims.acquire("A", main: false)
        claims.setFollow([])
        XCTAssertFalse(claims.keep.contains("A"))
    }
}
