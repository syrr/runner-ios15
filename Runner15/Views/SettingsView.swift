import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showSignOutConfirm = false
    @AppStorage("terminalFontSize") private var fontSize = 13.0

    var body: some View {
        List {
            Section(header: Text("账号")) {
                if let account = appState.enrollment?.account {
                    HStack {
                        Text("账号")
                        Spacer()
                        Text("@\(account.username)")
                            .foregroundColor(.secondary)
                    }
                }
                HStack {
                    Text("本设备")
                    Spacer()
                    Text(appState.presenceConnected ? "在线" : "离线")
                        .foregroundColor(
                            appState.presenceConnected ? .green : .secondary)
                }
            }
            Section(header: Text("终端")) {
                Stepper(value: $fontSize, in: 9...22, step: 1) {
                    HStack {
                        Text("终端字号")
                        Spacer()
                        Text("\(Int(fontSize))")
                            .foregroundColor(.secondary)
                    }
                }
            }
            Section(header: Text("关于")) {
                HStack {
                    Text("版本")
                    Spacer()
                    Text(versionText).foregroundColor(.secondary)
                }
                Text("非官方 iOS 15 客户端，基于 Runner 公开远程协议实现。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Section {
                Button("注销账号", role: .destructive) {
                    showSignOutConfirm = true
                }
                .frame(maxWidth: .infinity)
            } footer: {
                Text("注销将从账号中移除本设备（身份密钥保留，重新连接时指纹不变）。")
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("注销这台设备？", isPresented: $showSignOutConfirm,
                            titleVisibility: .visible) {
            Button("注销", role: .destructive) {
                Task { await appState.signOut() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从账号中移除本设备（身份密钥保留，重新连接时指纹不变）。")
        }
    }

    private var versionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"]
            as? String ?? "?"
        return "\(version) (\(build))"
    }
}
