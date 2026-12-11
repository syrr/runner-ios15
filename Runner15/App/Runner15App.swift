import SwiftUI

@main
struct Runner15App: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            if appState.enrollment != nil {
                HostListView()
                    .environmentObject(appState)
            } else {
                EnrollmentView()
                    .environmentObject(appState)
            }
        }
    }
}
