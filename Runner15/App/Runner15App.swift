import BackgroundTasks
import SwiftUI
import UIKit

/// Background-refresh registration must happen before launch
/// finishes, so it lives in the app delegate. The refresh wake
/// is best-effort only (system-throttled, needs Background App
/// Refresh on): it revives follow channels, lets overview
/// pushes land, and the notifier diffs against last seen state.
/// No push server exists, so a long-suspended app cannot be
/// woken reliably — see SessionNotifier.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static let refreshTaskId = "com.syrr.runner15.refresh"
    /// Set by the SwiftUI App init; BG launches still run it.
    static weak var appState: AppState?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions:
            [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.refreshTaskId,
            using: nil
        ) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.scheduleRefresh()
            let work = Task { @MainActor in
                await Self.runRefresh()
                refresh.setTaskCompleted(success: true)
            }
            refresh.expirationHandler = {
                work.cancel()
                refresh.setTaskCompleted(success: false)
            }
        }
        return true
    }

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskId)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    @MainActor
    private static func runRefresh() async {
        guard let appState, let enrollment = appState.enrollment
        else { return }
        // Hosts may not be loaded on a background launch; fetch
        // the directory (same request the home screen makes),
        // then claim follows for paired online nodes.
        if let hosts = try? await appState.api.listAccountHosts(
            credential: enrollment.credential) {
            appState.attention.update(
                hosts: hosts, credential: enrollment.credential,
                excluding: [])
        } else {
            appState.attention.resume()
        }
        // Give handshakes + overview pushes time to land; the
        // notifier posts transitions as they arrive.
        try? await Task.sleep(nanoseconds: 20_000_000_000)
    }

    /// Short grace after leaving the app so follow channels stay
    /// alive a little longer and near-term completions still
    /// notify. iOS caps this at roughly 30 s.
    func beginBackgroundGrace() {
        endBackgroundGrace()
        backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "session-notifications"
        ) { [weak self] in
            self?.endBackgroundGrace()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
            [weak self] in
            self?.endBackgroundGrace()
        }
    }

    private func endBackgroundGrace() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

@main
struct Runner15App: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self)
    private var appDelegate
    @StateObject private var appState: AppState
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let state = AppState()
        _appState = StateObject(wrappedValue: state)
        AppDelegate.appState = state
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if appState.enrollment != nil {
                    HomeView()
                } else {
                    EnrollmentView()
                }
            }
            .environmentObject(appState)
            .onChange(of: scenePhase) { phase in
                // Presence connection only while foregrounded: the
                // device shows online in the hub while the app is up.
                switch phase {
                case .active:
                    appState.presence.resume()
                    // Revives only follow/main channels that died
                    // while suspended; live ones keep their
                    // handshake. Transitions missed while away
                    // notify as catch-up via the notifier diff.
                    appState.attention.resume()
                    appState.notifier.ensureAuthorization()
                case .background:
                    appState.presence.pause()
                    // Follow channels are left up: iOS suspends
                    // them, and tearing them all down here would
                    // force a full re-handshake on every return.
                    // Grace + scheduled refresh keep notifications
                    // as timely as iOS allows without APNs.
                    appDelegate.beginBackgroundGrace()
                    AppDelegate.scheduleRefresh()
                default:
                    break
                }
            }
        }
    }
}
