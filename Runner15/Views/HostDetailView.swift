import RunnerCore
import SwiftUI

/// A remote host: connect/pair, then its sessions as one flat list
/// sorted by status (needsYou first, stopped last), then project.
struct HostDetailView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var connection: HostConnection
    @State private var pin = ""
    @FocusState private var pinFocused: Bool
    private let hosts: [ComputerHost]
    private let onSwitch: (ComputerHost) -> Void

    init(host: ComputerHost, hosts: [ComputerHost], credential: String,
         onSwitch: @escaping (ComputerHost) -> Void) {
        _connection = StateObject(wrappedValue: HostConnection(
            host: host, credential: credential))
        self.hosts = hosts
        self.onSwitch = onSwitch
    }

    var body: some View {
        Group {
            switch connection.state {
            case .idle, .connecting, .pairing:
                VStack(spacing: 12) {
                    ProgressView()
                    Text(connection.state == .pairing ? "配对中…" : "连接中…")
                        .foregroundColor(.secondary)
                }
            case .needsPin(let message):
                pinForm(message: message)
            case .connected, .reconnecting:
                sessionList
            case .failed(let message):
                VStack(spacing: 16) {
                    Text(message)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                    Button("重试") {
                        Task { await connection.connect() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            case .closed:
                VStack(spacing: 16) {
                    Text("已断开")
                        .foregroundColor(.secondary)
                    Button("重新连接") {
                        Task { await connection.connect() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle(connection.host.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { hostSwitchMenu }
        .task {
            connection.hapticsEnabled = true
            await connection.connect()
        }
        // No onDisappear disconnect: pushing a terminal also
        // disappears this view, and disconnecting there popped
        // the navigation straight back. HostConnection tears
        // down in deinit when this screen is popped for real.
    }

    /// Quick node switch without going back to the host list.
    /// Unpaired hosts land on their PIN form; offline are disabled.
    @ToolbarContentBuilder
    private var hostSwitchMenu: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                ForEach(hosts.filter { !$0.isSelfHost }) { host in
                    Button {
                        if host.id != connection.host.id { onSwitch(host) }
                    } label: {
                        let attention = appState.attention.counts[host.id] ?? 0
                        Label(
                            "\(host.name)\(attention > 0 ? "（\(attention) 待处理）" : "")",
                            systemImage: host.id == connection.host.id
                                ? "checkmark.circle.fill"
                                : (host.isOnline ? "circle.fill" : "circle"))
                    }
                    .disabled(!host.isOnline)
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right.circle")
            }
        }
    }

    // MARK: PIN pairing

    private func pinForm(message: String?) -> some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield")
                .font(.largeTitle)
                .foregroundColor(.secondary)
            Text("输入主机 PIN 配对")
                .font(.headline)
            Text("在主机 Runner 的设置 → Remote access 中查看或设置 6 位 PIN。配对后本设备会出现在主机的设备列表中，可随时撤销。")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
            if let fingerprint = connection.host.fingerprint {
                Text("主机指纹 \(fingerprint)")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
            }
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
            }
            TextField("6 位 PIN", text: $pin)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.title2.monospaced())
                .focused($pinFocused)
                .padding()
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(10)
                .onChange(of: pin) { value in
                    pin = String(value.filter(\.isNumber).prefix(6))
                }
            Button("配对") {
                let entered = pin
                pin = ""
                Task { await connection.pair(pin: entered) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(pin.count != 6)
        }
        .padding()
        .onAppear { pinFocused = true }
    }

    // MARK: Session list

    @ViewBuilder
    private var sessionList: some View {
        VStack(spacing: 0) {
            if case .reconnecting(let attempt) = connection.state {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text("连接断开，正在自动重连（第 \(attempt) 次）…")
                        .font(.caption)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.2))
            }
            if let overview = connection.overview {
                let entries = overview.orderedSessions()
                List {
                    ForEach(entries) { entry in
                        NavigationLink {
                            TerminalScreenView(
                                initialSessionId: entry.sessionId,
                                hosts: hosts,
                                connection: connection,
                                onSwitchHost: onSwitch)
                        } label: {
                            SessionRow(entry: entry)
                        }
                    }
                    if entries.isEmpty {
                        Text("主机上暂无会话")
                            .foregroundColor(.secondary)
                    }
                }
                .listStyle(.plain)
            } else {
                Spacer()
                ProgressView("加载会话…")
                Spacer()
            }
        }
    }
}

struct SessionRow: View {
    let entry: SessionEntry
    var isCurrent = false

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.body.weight(
                        entry.status == "needsYou" ? .semibold : .regular))
                    .lineLimit(1)
                if !entry.detail.isEmpty {
                    Text(entry.detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if entry.unread {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 8, height: 8)
            }
            Text(statusText)
                .font(.caption.weight(
                    entry.status == "needsYou" ? .bold : .regular))
                .foregroundColor(entry.status == "needsYou" ? .orange : .secondary)
        }
        .padding(.vertical, 2)
        .opacity(entry.isStopped ? 0.5 : 1)
        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.15) : nil)
    }

    private var statusColor: Color {
        switch entry.status {
        case "working": return .green
        case "needsYou": return .orange
        case "starting": return .yellow
        case "error": return .red
        case "stopped": return .gray
        default: return .blue
        }
    }

    private var statusText: String {
        switch entry.status {
        case "working": return "运行中"
        case "needsYou": return "等你"
        case "starting": return "启动中"
        case "error": return "出错"
        case "stopped": return "已停止"
        case "idle": return "空闲"
        default: return entry.status
        }
    }
}
