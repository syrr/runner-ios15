import SwiftUI

@main
struct Runner15App: App {
    @StateObject private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase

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
                    // handshake.
                    appState.attention.resume()
                case .background:
                    appState.presence.pause()
                    // Follow channels are left up: iOS suspends
                    // them, and tearing them all down here would
                    // force a full re-handshake on every return.
                default:
                    break
                }
            }
        }
    }
}
