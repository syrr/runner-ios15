import Foundation

/// Pure decision logic for the voice-model downloader, kept in
/// RunnerCore so the stall / source-rotation rules are unit
/// tested without a network. The app owns URLSession; this owns
/// "when do we give up on a source" and "which source first".
public enum ModelDownloadPolicy {
    /// Abort a source that has produced no bytes at all this
    /// long after the attempt started. This is a hard deadline
    /// enforced by an app-side watchdog, independent of
    /// URLSession timeouts (which did not fire in the field:
    /// `waitsForConnectivity` can park a task before the
    /// request timer ever starts, leaving 0% forever).
    public static let firstByteDeadline: TimeInterval = 20
    /// Abort a source whose byte stream has been silent this
    /// long mid-download; resume from .part on the next source.
    public static let stallDeadline: TimeInterval = 20
    /// Per-source probe budget (Range 0-0) before downloading.
    public static let probeDeadline: TimeInterval = 8

    public enum AbortReason: Equatable {
        case noFirstByte
        case stalled
    }

    /// nil = keep going. `receivedThisAttempt` counts only bytes
    /// from this attempt (not the resumed .part prefix), so a
    /// resumed download that receives nothing still aborts.
    public static func abortReason(
        startedAt: Date, lastByteAt: Date?,
        receivedThisAttempt: Int64, now: Date
    ) -> AbortReason? {
        if receivedThisAttempt == 0 {
            return now.timeIntervalSince(startedAt) >= firstByteDeadline
                ? .noFirstByte : nil
        }
        guard let lastByteAt else { return .stalled }
        return now.timeIntervalSince(lastByteAt) >= stallDeadline
            ? .stalled : nil
    }

    /// One probe outcome per source, in the caller's canonical
    /// order. `duration` nil = probe failed/timed out.
    public struct ProbeResult: Equatable {
        public let index: Int
        public let duration: TimeInterval?
        public init(index: Int, duration: TimeInterval?) {
            self.index = index
            self.duration = duration
        }
    }

    /// Fastest responding source first; failed probes keep their
    /// canonical relative order after the responders (a failed
    /// 1-byte probe does not prove the full download would
    /// fail, so they stay in the fallback chain).
    public static func orderedSourceIndices(
        probes: [ProbeResult]
    ) -> [Int] {
        let responders = probes
            .filter { $0.duration != nil }
            .sorted {
                if $0.duration! != $1.duration! {
                    return $0.duration! < $1.duration!
                }
                return $0.index < $1.index
            }
        let failures = probes
            .filter { $0.duration == nil }
            .sorted { $0.index < $1.index }
        return (responders + failures).map(\.index)
    }

    /// "12.3 MB" style, one decimal, decimal units (matches the
    /// ~239 MB figure shown to the user).
    public static func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / 1_000_000
        if mb >= 0.05 {
            return String(format: "%.1f MB", mb)
        }
        return "\(bytes) B"
    }

    /// "0:23" / "12:05" elapsed clock.
    public static func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
