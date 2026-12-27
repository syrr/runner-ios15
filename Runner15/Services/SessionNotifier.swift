import Foundation
import RunnerCore
import UIKit
import UserNotifications

/// Local notifications for session transitions across all
/// followed nodes (task finished / needs decision / error /
/// mission ask), fed by the same overview pushes the badges use
/// — no extra hub traffic, nothing beyond desktop scope.
///
/// Delivery limits (no push server): notifications fire during
/// the short background-task grace after leaving and when a
/// BGAppRefresh wake happens to run. In the foreground there is
/// no banner — the session list status colour is the signal
/// (boss, 2026-12-27). A long-suspended or killed app cannot
/// be woken reliably without APNs.
@MainActor
final class SessionNotifier: NSObject, ObservableObject,
    UNUserNotificationCenterDelegate {
    static let enabledKey = "sessionNotifications"

    /// Last seen state per host; nil entry = baseline not yet set.
    private var lastSnapshots: [String: [String: SessionSnapshot]] = [:]
    private var lastAsks: [String: [String: String]] = [:]
    private var ingestScheduled = false

    var isEnabled: Bool {
        // Default on: boss asked for the feature; Settings can
        // turn it off.
        UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool
            ?? true
    }

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    /// Ask once (first launch with the feature on, or when the
    /// Settings toggle is switched on). Denial is respected;
    /// the toggle then simply has no visible effect.
    func ensureAuthorization() {
        guard isEnabled else { return }
        UNUserNotificationCenter.current()
            .getNotificationSettings { settings in
                guard settings.authorizationStatus == .notDetermined
                else { return }
                UNUserNotificationCenter.current()
                    .requestAuthorization(
                        options: [.alert, .sound, .badge]) { _, _ in }
            }
    }

    /// Called on any pool change. objectWillChange fires before
    /// the new overview lands, so coalesce and read on the next
    /// runloop turn, when values are current.
    func scheduleIngest(pool: ConnectionPool) {
        guard !ingestScheduled else { return }
        ingestScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.ingestScheduled = false
            self.ingest(pool: pool)
        }
    }

    private func ingest(pool: ConnectionPool) {
        var badgeTotal = 0
        for (host, overview) in pool.overviewSnapshots() {
            badgeTotal += overview.orangeBadgeCount
                + overview.errorBadgeCount
            let snapshots = overview.sessionSnapshots()
            let asks = overview.missionAsks()
            let events = sessionTransitionEvents(
                previous: lastSnapshots[host.id],
                current: snapshots,
                previousAsks: lastAsks[host.id],
                currentAsks: asks)
            lastSnapshots[host.id] = snapshots
            lastAsks[host.id] = asks
            guard isEnabled else { continue }
            for event in events {
                post(event, hostName: host.name, badge: badgeTotal)
            }
        }
        if isEnabled {
            UIApplication.shared.applicationIconBadgeNumber = badgeTotal
        }
    }

    /// Sign-out: forget baselines so a different account never
    /// diffs against the previous one's sessions.
    func reset() {
        lastSnapshots = [:]
        lastAsks = [:]
        UIApplication.shared.applicationIconBadgeNumber = 0
    }

    private func post(_ event: SessionEvent, hostName: String,
                      badge: Int) {
        let content = UNMutableNotificationContent()
        switch event.kind {
        case .needsYou:
            content.title = "等你决策"
            content.body = "\(hostName) · \(event.title)"
        case .finished:
            content.title = "任务完成"
            content.body = "\(hostName) · \(event.title)"
        case .error:
            content.title = "会话出错"
            content.body = "\(hostName) · \(event.title)"
        case .missionAsk:
            content.title = "等你决策"
            content.body = "\(hostName) · \(event.title)"
        }
        content.sound = .default
        content.badge = NSNumber(value: badge)
        // One pending notification per session+kind: a repeat
        // transition replaces rather than stacks.
        let request = UNNotificationRequest(
            identifier: "session-\(event.sessionId)-\(event.kind)",
            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // Foreground: no banner (boss, 2026-12-27 — in-app banner
    // steals attention; the session list status colour is the
    // in-app signal: needsYou/unread orange, error red).
    // Badge only; background delivery is unaffected.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.badge])
    }
}
