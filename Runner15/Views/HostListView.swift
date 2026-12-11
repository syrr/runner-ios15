import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var appState: AppState
    @State private var hosts: [ComputerHost] = []
    @State private var selectedHostId: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showSignOutConfirm = false
    @State private var showReenrollAlert = false

    var body: some View {
        NavigationView {
            List {
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundColor(.red)
                    }
                }
                Section(header: Text("节点")) {
                    if hosts.isEmpty && !isLoading {
                        Text("暂无节点").foregroundColor(.secondary)
                    }
                    ForEach(hosts) { host in
                        if host.isOnline, !host.isSelfHost,
                           let credential = appState.enrollment?.credential {
                            NavigationLink(
                                tag: host.id,
                                selection: $selectedHostId
                            ) {
                                HostDetailView(
                                    host: host,
                                    hosts: hosts,
                                    credential: credential,
                                    onSwitch: { selectedHostId = $0.id })
                                    .id(host.id)
                            } label: {
                                HostRow(
                                    host: host,
                                    presenceConnected: appState.presenceConnected,
                                    attention: appState.attention.counts[host.id] ?? 0)
                            }
                        } else {
                            HostRow(
                                host: host,
                                presenceConnected: appState.presenceConnected,
                                attention: appState.attention.counts[host.id] ?? 0)
                        }
                    }
                }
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
                    Button("注销") { showSignOutConfirm = true }
                }
            }
            .refreshable { await load() }
            .task { await load() }
            .onChange(of: selectedHostId) { _ in updateAttention() }
            .overlay {
                if isLoading && hosts.isEmpty {
                    ProgressView("加载中…")
                }
            }
            .confirmationDialog("注销这台设备？", isPresented: $showSignOutConfirm,
                                titleVisibility: .visible) {
                Button("注销", role: .destructive) {
                    Task { await appState.signOut() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将从账号中移除本设备（身份密钥保留，重新连接时指纹不变）。")
            }
            .alert("登录已失效", isPresented: $showReenrollAlert) {
                Button("重新连接账号") { appState.clearEnrollment() }
                Button("稍后", role: .cancel) {}
            } message: {
                Text("本设备的注册已被移除或失效，需要重新连接账号。")
            }
        }
        .navigationViewStyle(.stack)
    }

    private func updateAttention() {
        guard let credential = appState.enrollment?.credential else { return }
        appState.attention.update(
            hosts: hosts, credential: credential, excluding: selectedHostId)
    }

    private func load() async {
        guard let credential = appState.enrollment?.credential else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await appState.api.listAccountHosts(credential: credential)
            hosts = result.sorted {
                if $0.isSelfHost != $1.isSelfHost { return $0.isSelfHost }
                if $0.isOnline != $1.isOnline { return $0.isOnline }
                return $0.name.localizedCompare($1.name) == .orderedAscending
            }
            errorMessage = nil
            updateAttention()
        } catch let error as APIError where error.isUnauthenticated {
            showReenrollAlert = true
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? "加载失败"
        }
    }
}

private struct HostRow: View {
    let host: ComputerHost
    /// This device is online exactly while its presence connection
    /// is up, whatever the last directory fetch said.
    var presenceConnected = false
    /// Sessions on this host waiting for the person (follow badge).
    var attention = 0

    private var isOnline: Bool {
        host.isOnline || (host.isSelfHost && presenceConnected)
    }

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(isOnline ? Color.green : Color.gray)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(host.name).font(.headline)
                    if host.isSelfHost {
                        Text("本设备")
                            .font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(4)
                    }
                    if attention > 0 {
                        Text("\(attention) 待处理")
                            .font(.caption2.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.orange)
                            .cornerRadius(8)
                    }
                }
                Text(detailLine)
                    .font(.caption)
                    .foregroundColor(.secondary)
                if !isOnline, let lastSeen = host.lastSeenAt {
                    Text("上次在线 \(lastSeen)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            Text(isOnline ? "在线" : "离线")
                .font(.caption)
                .foregroundColor(isOnline ? .green : .secondary)
        }
        .padding(.vertical, 2)
    }

    private var detailLine: String {
        guard let info = host.info else { return host.fingerprint ?? "" }
        return "\(info.platform) · \(info.osVersion) · Runner \(info.runnerVersion)"
    }
}
