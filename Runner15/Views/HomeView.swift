import SwiftUI
import UIKit

/// Home screen: the node/session accordion. Tapping a session
/// pushes the terminal (no back button there; ☰ drawer + ✕ close).
struct HomeView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var model = AccordionModel()

    private var selfDeviceName: String {
        model.hosts.first(where: \.isSelfHost)?.name
            ?? UIDevice.current.name
    }

    var body: some View {
        NavigationView {
            AccordionView(model: model) { host, sessionId in
                model.openSession(host: host, sessionId: sessionId)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            // Terminal overlay has its own title bar; hide the
            // home navigation bar while it is up.
            .navigationBarHidden(model.showTerminal)
            .toolbar {
                // 远程节点 | stretch | @username, this device, ⚙.
                // The self host lives here, not in the node list.
                ToolbarItem(placement: .navigationBarLeading) {
                    Text("远程节点").font(.headline)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 7) {
                        if let account = appState.enrollment?.account {
                            Text("@\(account.username)")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                        Text(selfDeviceName)
                            .font(.caption2)
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.13))
                            .cornerRadius(4)
                        NavigationLink {
                            SettingsView()
                        } label: {
                            Image(systemName: "gearshape")
                        }
                    }
                }
            }
            // Terminal is a plain overlay, not a navigation push:
            // push/pop animations (list slide-in, keyboard
            // accessory sweep) never looked right here.
            .overlay {
                if model.showTerminal {
                    TerminalScreenView(model: model)
                        .transition(.opacity)
                        .zIndex(1)
                }
            }
            .animation(.easeInOut(duration: 0.15),
                       value: model.showTerminal)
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
