import SwiftUI

/// Home screen: the node/session accordion. Tapping a session
/// pushes the terminal (no back button there; ☰ drawer + ✕ close).
struct HomeView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var model = AccordionModel()

    var body: some View {
        NavigationView {
            AccordionView(model: model) { host, sessionId in
                model.openSession(host: host, sessionId: sessionId)
            }
            .navigationTitle("远程节点")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if let account = appState.enrollment?.account {
                        Text("@\(account.username)")
                            .foregroundColor(.secondary)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink {
                        SettingsView()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .background(
                NavigationLink(isActive: $model.showTerminal) {
                    TerminalScreenView(model: model)
                } label: {
                    EmptyView()
                }
                .hidden())
            .refreshable { await model.load(force: true) }
            .task {
                model.attach(appState: appState)
                await model.load()
            }
            .overlay {
                if model.isLoadingHosts && model.hosts.isEmpty {
                    ProgressView("加载中…")
                }
            }
            .alert("登录已失效", isPresented: $model.showReenrollAlert) {
                Button("重新连接账号") { appState.clearEnrollment() }
                Button("稍后", role: .cancel) {}
            } message: {
                Text("本设备的注册已被移除或失效，需要重新连接账号。")
            }
        }
        .navigationViewStyle(.stack)
    }
}
