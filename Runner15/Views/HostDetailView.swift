import RunnerCore
import SwiftUI

/// A remote host: connect/pair, then its tabs/missions/sessions.
struct HostDetailView: View {
    @StateObject private var connection: HostConnection
    @State private var pin = ""
    @FocusState private var pinFocused: Bool

    init(host: ComputerHost, credential: String) {
        _connection = StateObject(wrappedValue: HostConnection(
            host: host, credential: credential))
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
            case .connected:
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
        .task { await connection.connect() }
        // No onDisappear disconnect: pushing a terminal also
        // disappears this view, and disconnecting there popped
        // the navigation straight back. HostConnection tears
        // down in deinit when this screen is popped for real.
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
        if let overview = connection.overview {
            List {
                ForEach(sections(overview)) { section in
                    Section(header: Text(section.title)) {
                        ForEach(section.rows) { row in
                            NavigationLink {
                                TerminalScreenView(
                                    sessionId: row.sessionId,
                                    title: row.title,
                                    connection: connection)
                            } label: {
                                SessionRow(row: row)
                            }
                        }
                    }
                }
                if overview.sessions.isEmpty {
                    Text("主机上暂无会话")
                        .foregroundColor(.secondary)
                }
            }
            .listStyle(.insetGrouped)
        } else {
            ProgressView("加载会话…")
        }
    }

    struct Row: Identifiable {
        var sessionId: String
        var title: String
        var subtitle: String
        var status: String
        var unread: Bool
        var id: String { sessionId }
    }

    struct SessionSection: Identifiable {
        var id: String
        var title: String
        var rows: [Row]
    }

    /// Groups sessions by tab then mission, following sidebar order
    /// when present; shells are listed under their tab/mission too.
    private func sections(_ overview: Overview) -> [SessionSection] {
        var result: [SessionSection] = []
        var seen = Set<String>()

        func row(_ sessionId: String, fallbackTitle: String?) -> Row? {
            guard !seen.contains(sessionId),
                  let info = overview.sessions[sessionId] else { return nil }
            seen.insert(sessionId)
            let rawTitle = info.title.flatMap { $0.isEmpty ? nil : $0 }
            let title: String
            var parts: [String] = []
            if info.kind == "shell" {
                // Host titles shells by command name (pwsh.exe);
                // that belongs in the subtitle, not the row title.
                title = "Shell"
                if let rawTitle { parts.append(rawTitle) }
            } else {
                title = rawTitle ?? fallbackTitle.flatMap { $0.isEmpty ? nil : $0 } ?? sessionId
                if let runtime = info.runtime { parts.append(runtime) }
            }
            if let cwd = info.cwd { parts.append(cwd) }
            return Row(
                sessionId: sessionId,
                title: title,
                subtitle: parts.joined(separator: " · "),
                status: info.status,
                unread: info.unread)
        }

        func tabSection(_ tab: Overview.Tab) {
            var rows: [Row] = []
            for sessionId in tab.paneSessions {
                if let r = row(sessionId, fallbackTitle: tab.name) { rows.append(r) }
            }
            for sessionId in tab.shells {
                if let r = row(sessionId, fallbackTitle: "Shell") { rows.append(r) }
            }
            if !rows.isEmpty {
                let name = tab.name.flatMap { $0.isEmpty ? nil : $0 }
                result.append(SessionSection(
                    id: "tab-\(tab.id)",
                    title: name ?? rows.first?.title ?? "标签页",
                    rows: rows))
            }
        }

        func missionSection(_ mission: Overview.Mission) {
            var rows: [Row] = []
            for member in mission.members {
                if let r = row(member.session, fallbackTitle: "@\(member.handle)") {
                    rows.append(r)
                }
            }
            for sessionId in mission.shells {
                if let r = row(sessionId, fallbackTitle: "Shell") { rows.append(r) }
            }
            let asks = mission.asks.isEmpty
                ? ""
                : " · \(mission.asks.count) 个待回答"
            if !rows.isEmpty {
                result.append(SessionSection(
                    id: "mission-\(mission.id)",
                    title: "\(mission.title)\(asks)",
                    rows: rows))
            }
        }

        if let sidebar = overview.sidebar {
            let tabsById = Dictionary(uniqueKeysWithValues: overview.tabs.map { ($0.id, $0) })
            let missionsById = Dictionary(
                uniqueKeysWithValues: overview.missions.map { ($0.id, $0) })
            let ordered = sidebar.sorted {
                ($0.pinnedPosition ?? Int.max, $0.position)
                    < ($1.pinnedPosition ?? Int.max, $1.position)
            }
            for node in ordered {
                switch node.kind {
                case "tab":
                    if let tab = tabsById[node.id] { tabSection(tab) }
                case "mission":
                    if let mission = missionsById[node.id] { missionSection(mission) }
                default:
                    break
                }
            }
        }
        for tab in overview.tabs { tabSection(tab) }
        for mission in overview.missions { missionSection(mission) }

        let rest = overview.sessions.keys.sorted().compactMap {
            row($0, fallbackTitle: nil)
        }
        if !rest.isEmpty {
            result.append(SessionSection(id: "rest", title: "其他会话", rows: rest))
        }
        return result
    }
}

private struct SessionRow: View {
    let row: HostDetailView.Row

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .lineLimit(1)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if row.unread {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 8, height: 8)
            }
            Text(statusText)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var statusColor: Color {
        switch row.status {
        case "working": return .green
        case "needsYou": return .orange
        case "starting": return .yellow
        case "error": return .red
        case "stopped": return .gray
        default: return .blue
        }
    }

    private var statusText: String {
        switch row.status {
        case "working": return "运行中"
        case "needsYou": return "等你"
        case "starting": return "启动中"
        case "error": return "出错"
        case "stopped": return "已停止"
        case "idle": return "空闲"
        default: return row.status
        }
    }
}
