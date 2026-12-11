import SwiftUI

@main
struct Runner15App: App {
    @StateObject private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if appState.enrollment != nil {
                    HostListView()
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
                    appState.attention.resume()
                case .background:
                    appState.presence.pause()
                    appState.attention.stopAll()
                default:
                    break
                }
            }
        }
    }
}
