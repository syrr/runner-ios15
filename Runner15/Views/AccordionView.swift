import RunnerCore
import SwiftUI

/// Node/session accordion: nodes are level one (single-open),
/// sessions level two. Used as the home screen and, unchanged,
/// inside the terminal drawer. Tapping a session calls
/// `onSelectSession` (home: push terminal; drawer: switch + close).
struct AccordionView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var model: AccordionModel
    /// Drawer only: hide the first node's top separator. That
    /// hairline under the title bar made the flat drawer read
    /// as a second stacked card; separators between nodes stay.
    var hideFirstNodeTopSeparator = false
    var onSelectSession: (ComputerHost, String) -> Void

    var body: some View {
        List {
            if let errorMessage = model.errorMessage {
                Section {
                    Text(errorMessage).foregroundColor(.red)
                }
            }
            Section {
                // The self host is shown in the home title bar,
                // not as a node row.
                let remoteHosts = model.hosts.filter { !$0.isSelfHost }
                if remoteHosts.isEmpty && !model.isLoadingHosts {
                    Text("暂无节点").foregroundColor(.secondary)
                }
                ForEach(Array(remoteHosts.enumerated()),
                        id: \.element.id) { index, host in
                    hostRow(host)
                        .listRowSeparator(
                            hideFirstNodeTopSeparator && index == 0
                                ? .hidden : .automatic,
                            edges: .top)
                    if model.expandedHostId == host.id {
                        expandedContent(host)
                    }
                }
            }
        }
    }

    // MARK: Host row

    @ViewBuilder
    private func hostRow(_ host: ComputerHost) -> some View {
        let expandable = host.isOnline && !host.isSelfHost
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { model.toggle(host) }
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(isOnline(host) ? Color.green : Color.gray)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(host.name).font(.headline)
                        let badges = model.badges(for: host)
                        if badges.red > 0 {
                            Text("\(badges.red) 出错")
                                .font(.caption2.bold())
                                .foregroundColor(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.red)
                                .cornerRadius(8)
                        }
                        if badges.orange > 0 {
                            Text("\(badges.orange) 待处理")
                                .font(.caption2.bold())
                                .foregroundColor(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.orange)
                                .cornerRadius(8)
                        }
                    }
                    Text(detailLine(host))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if expandable {
                    Image(systemName: "chevron.down")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                        .rotationEffect(.degrees(
                            model.expandedHostId == host.id ? 0 : -90))
                } else {
                    Text(isOnline(host) ? "在线" : "离线")
                        .font(.caption)
                        .foregroundColor(isOnline(host) ? .green : .secondary)
                }
            }
            .padding(.vertical, 2)
            .opacity(expandable || host.isSelfHost ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!expandable)
    }

    private func isOnline(_ host: ComputerHost) -> Bool {
        host.isOnline || (host.isSelfHost && appState.presenceConnected)
    }

    /// Second (last) line of the host row: system detail while
    /// online, last-seen while offline.
    private func detailLine(_ host: ComputerHost) -> String {
        if !isOnline(host), let lastSeen = host.lastSeenAt {
            if let info = host.info {
                return "\(info.platform) · 上次在线 \(lastSeen)"
            }
            return "上次在线 \(lastSeen)"
        }
        guard let info = host.info else { return host.fingerprint ?? "" }
        return "\(info.platform) · \(info.osVersion) · Runner \(info.runnerVersion)"
    }

    // MARK: Expanded content (sessions / PIN / status)

    @ViewBuilder
    private func expandedContent(_ host: ComputerHost) -> some View {
        if let connection = model.connection(for: host.id) {
            switch connection.state {
            case .idle, .connecting, .pairing:
                HStack(spacing: 10) {
                    ProgressView()
                    Text(connection.state == .pairing ? "配对中…" : "连接中…")
                        .foregroundColor(.secondary)
                }
                .padding(.leading, 22)
            case .needsPin(let message):
                PinPairingView(connection: connection, message: message)
            case .connected, .reconnecting:
                if case .reconnecting(let attempt) = connection.state {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.8)
                        Text("连接断开，正在自动重连（第 \(attempt) 次）…")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                    .padding(.leading, 22)
                }
                sessionRows(host: host, connection: connection)
            case .failed(let message):
                statusRow(message) { Task { await connection.connect() } }
            case .closed:
                statusRow("已断开") { Task { await connection.connect() } }
            case .paused:
                statusRow("主机已暂停远程访问") {
                    Task { await connection.connect() }
                }
            }
        } else {
            HStack(spacing: 10) {
                ProgressView()
                Text("连接中…").foregroundColor(.secondary)
            }
            .padding(.leading, 22)
        }
    }

    private func statusRow(_ message: String,
                           retry: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Text(message)
                .font(.callout)
                .foregroundColor(.secondary)
            Spacer()
            Button("重试", action: retry)
                .buttonStyle(.bordered)
        }
        .padding(.leading, 22)
    }

    @ViewBuilder
    private func sessionRows(host: ComputerHost,
                             connection: HostConnection) -> some View {
        if let overview = connection.overview {
            let entries = overview.orderedSessions()
            if entries.isEmpty {
                Text("主机上暂无会话")
                    .foregroundColor(.secondary)
                    .padding(.leading, 22)
            }
            ForEach(entries) { entry in
                Button {
                    onSelectSession(host, entry.sessionId)
                } label: {
                    SessionRow(
                        entry: entry,
                        isCurrent: model.terminalHostId == host.id
                            && model.terminalSessionId == entry.sessionId
                            && model.showTerminal)
                        .padding(.leading, 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } else {
            HStack(spacing: 10) {
                ProgressView()
                Text("加载会话…").foregroundColor(.secondary)
            }
            .padding(.leading, 22)
        }
    }
}

/// PIN pairing form, shown inline under an expanded unpaired node
/// (home accordion and drawer alike).
struct PinPairingView: View {
    @ObservedObject var connection: HostConnection
    let message: String?
    @State private var pin = ""
    @FocusState private var pinFocused: Bool

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .foregroundColor(.secondary)
                Text("输入主机 PIN 配对").font(.headline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("在主机 Runner 的设置 → Remote access 中查看或设置 6 位 PIN。配对后本设备会出现在主机的设备列表中，可随时撤销。")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let fingerprint = connection.host.fingerprint {
                Text("主机指纹 \(fingerprint)")
                    .font(.caption.monospaced())
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let message {
                Text(message)
                    .font(.callout)
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 10) {
                TextField("6 位 PIN", text: $pin)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.center)
                    .font(.title3.monospaced())
                    .focused($pinFocused)
                    .padding(.vertical, 8)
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
        }
        .padding(.leading, 22)
        .padding(.vertical, 4)
        .onAppear { pinFocused = true }
    }
}

struct SessionRow: View {
    let entry: SessionEntry
    var isCurrent = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.body.weight(
                        entry.unread || entry.status == "needsYou"
                            ? .semibold : .regular))
                    .lineLimit(1)
                if !entry.detail.isEmpty {
                    Text(entry.detail)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            StatusCapsule(text: statusText, color: statusColor,
                          blinking: entry.status == "starting")
                // Fresh capsule per session/status so a reused row
                // never inherits another row's blink animation.
                .id("\(entry.sessionId)-\(entry.status)")
        }
        .padding(.vertical, 2)
        .opacity(entry.isStopped ? 0.5 : 1)
        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.15) : nil)
    }

    /// Status colors (user-finalized): error red, needsYou /
    /// unread orange, working green, starting green blinking,
    /// idle gray, stopped light gray, unknown gray.
    private var statusColor: Color {
        switch entry.status {
        case "error": return .red
        case "needsYou": return .orange
        case "working", "starting": return .green
        case "idle": return entry.unread ? .orange : .gray
        case "stopped": return Color.gray.opacity(0.45)
        default: return .gray
        }
    }

    private var statusText: String {
        switch entry.status {
        case "working": return "运行中"
        case "needsYou": return "等你"
        case "starting": return "启动中"
        case "error": return "出错"
        case "stopped": return "已停止"
        case "idle": return entry.unread ? "未读" : "空闲"
        default: return entry.status
        }
    }
}

/// Status capsule: the status text on a tinted pill, replacing
/// the old left dot + right text pair. `blinking` (starting)
/// breathes via opacity. Callers key it by session+status so
/// List reuse can't carry the animation onto another row.
private struct StatusCapsule: View {
    let text: String
    let color: Color
    let blinking: Bool
    @State private var dim = false

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(color)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(color.opacity(0.15))
            .clipShape(Capsule())
            .opacity(dim ? 0.35 : 1)
            .onAppear {
                guard blinking else { return }
                withAnimation(.easeInOut(duration: 0.6)
                    .repeatForever(autoreverses: true)) {
                    dim = true
                }
            }
    }
}
