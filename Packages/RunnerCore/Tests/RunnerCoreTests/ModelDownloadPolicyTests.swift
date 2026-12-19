import XCTest
@testable import RunnerCore

final class ModelDownloadPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testNoFirstByteAbortsAtDeadline() {
        XCTAssertNil(ModelDownloadPolicy.abortReason(
            startedAt: t0, lastByteAt: nil, receivedThisAttempt: 0,
            now: t0.addingTimeInterval(19.9)))
        XCTAssertEqual(ModelDownloadPolicy.abortReason(
            startedAt: t0, lastByteAt: nil, receivedThisAttempt: 0,
            now: t0.addingTimeInterval(20)), .noFirstByte)
        // The field failure: 10 minutes at 0% must abort.
        XCTAssertEqual(ModelDownloadPolicy.abortReason(
            startedAt: t0, lastByteAt: nil, receivedThisAttempt: 0,
            now: t0.addingTimeInterval(600)), .noFirstByte)
    }

    func testResumedAttemptWithNoNewBytesStillAborts() {
        // .part prefix does not count as received bytes.
        XCTAssertEqual(ModelDownloadPolicy.abortReason(
            startedAt: t0, lastByteAt: nil, receivedThisAttempt: 0,
            now: t0.addingTimeInterval(25)), .noFirstByte)
    }

    func testStallAfterBytesAborts() {
        let last = t0.addingTimeInterval(30)
        XCTAssertNil(ModelDownloadPolicy.abortReason(
            startedAt: t0, lastByteAt: last, receivedThisAttempt: 5_000,
            now: last.addingTimeInterval(19)))
        XCTAssertEqual(ModelDownloadPolicy.abortReason(
            startedAt: t0, lastByteAt: last, receivedThisAttempt: 5_000,
            now: last.addingTimeInterval(20)), .stalled)
    }

    func testSlowTrickleKeepsGoing() {
        // Bytes arriving, however slowly, reset the stall clock.
        XCTAssertNil(ModelDownloadPolicy.abortReason(
            startedAt: t0,
            lastByteAt: t0.addingTimeInterval(590),
            receivedThisAttempt: 100,
            now: t0.addingTimeInterval(600)))
    }

    func testFastestProbeFirstFailuresKeepOrder() {
        let probes = [
            ModelDownloadPolicy.ProbeResult(index: 0, duration: nil),
            ModelDownloadPolicy.ProbeResult(index: 1, duration: 2.5),
            ModelDownloadPolicy.ProbeResult(index: 2, duration: 0.4),
            ModelDownloadPolicy.ProbeResult(index: 3, duration: nil),
        ]
        XCTAssertEqual(
            ModelDownloadPolicy.orderedSourceIndices(probes: probes),
            [2, 1, 0, 3])
    }

    func testAllProbesFailKeepsCanonicalOrder() {
        let probes = (0..<4).map {
            ModelDownloadPolicy.ProbeResult(index: $0, duration: nil)
        }
        XCTAssertEqual(
            ModelDownloadPolicy.orderedSourceIndices(probes: probes),
            [0, 1, 2, 3])
    }

    func testProbeTieBreaksByCanonicalOrder() {
        let probes = [
            ModelDownloadPolicy.ProbeResult(index: 0, duration: 1),
            ModelDownloadPolicy.ProbeResult(index: 1, duration: 1),
        ]
        XCTAssertEqual(
            ModelDownloadPolicy.orderedSourceIndices(probes: probes),
            [0, 1])
    }

    func testFormatting() {
        XCTAssertEqual(ModelDownloadPolicy.formatBytes(0), "0 B")
        XCTAssertEqual(
            ModelDownloadPolicy.formatBytes(12_340_000), "12.3 MB")
        XCTAssertEqual(
            ModelDownloadPolicy.formatBytes(239_549_735), "239.5 MB")
        XCTAssertEqual(ModelDownloadPolicy.formatElapsed(0), "0:00")
        XCTAssertEqual(ModelDownloadPolicy.formatElapsed(23), "0:23")
        XCTAssertEqual(ModelDownloadPolicy.formatElapsed(725), "12:05")
    }
}
