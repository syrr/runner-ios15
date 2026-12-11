import RunnerCore
import SwiftTerm
import SwiftUI
import UIKit

/// Terminal screen with a drawer: swipe from the left edge (or the
/// toolbar button) to reveal nodes + this node's sessions, tap to
/// switch. Pinch adjusts font size; screen stays awake here.
struct TerminalScreenView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject var connection: HostConnection
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @State private var currentSessionId: String
    @State private var drawerOpen = false
    @State private var pinchBase: Double?
    private let hosts: [ComputerHost]
    private let onSwitchHost: (ComputerHost) -> Void

    init(initialSessionId: String, hosts: [ComputerHost],
         connection: HostConnection,
         onSwitchHost: @escaping (ComputerHost) -> Void) {
        _currentSessionId = State(initialValue: initialSessionId)
        self.hosts = hosts
        self.connection = connection
        self.onSwitchHost = onSwitchHost
    }

    private var entries: [SessionEntry] {
        connection.overview?.orderedSessions() ?? []
    }

    private var currentTitle: String {
        entries.first { $0.sessionId == currentSessionId }?.title ?? "终端"
    }

    var body: some View {
        ZStack(alignment: .leading) {
            TerminalPage(sessionId: currentSessionId, connection: connection,
                         fontSize: $fontSize)
                .id(currentSessionId)

            // Left-edge swipe target to pull the drawer out. Narrow
            // so terminal scrolling/selection elsewhere is untouched.
            Color.clear
                .frame(width: 20)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 15)
                        .onEnded { value in
                            if value.translation.width > 45,
                               abs(value.translation.width)
                                   > abs(value.translation.height) * 1.5 {
                                withAnimation(.easeOut(duration: 0.25)) {
                                    drawerOpen = true
                                }
                            }
                        })

            if drawerOpen {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .onTapGesture { closeDrawer() }
                    .transition(.opacity)
                drawer
                    .transition(.move(edge: .leading))
            }
        }
        .simultaneousGesture(pinchGesture)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    withAnimation(.easeOut(duration: 0.25)) {
                        drawerOpen.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                }
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button {
                    fontSize = max(9, fontSize - 1)
                } label: {
                    Image(systemName: "textformat.size.smaller")
                }
                Button {
                    fontSize = min(22, fontSize + 1)
                } label: {
                    Image(systemName: "textformat.size.larger")
                }
            }
        }
        .navigationTitle(currentTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private var pinchGesture: some Gesture {
        MagnificationGesture()
            .onChanged { scale in
                if pinchBase == nil { pinchBase = fontSize }
                if let base = pinchBase {
                    fontSize = min(22, max(9, (base * scale * 2).rounded() / 2))
                }
            }
            .onEnded { _ in pinchBase = nil }
    }

    private func closeDrawer() {
        withAnimation(.easeOut(duration: 0.25)) { drawerOpen = false }
    }

    // MARK: Drawer

    private var drawer: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("节点")
                .font(.caption.bold())
                .foregroundColor(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 14)
                .padding(.bottom, 6)
            ForEach(hosts.filter { !$0.isSelfHost }) { host in
                drawerHostRow(host)
            }
            Divider().padding(.vertical, 8)
            Text("\(connection.host.name) 的会话")
                .font(.caption.bold())
                .foregroundColor(.secondary)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(entries) { entry in
                        Button {
                            currentSessionId = entry.sessionId
                            closeDrawer()
                        } label: {
                            SessionRow(
                                entry: entry,
                                isCurrent: entry.sessionId == currentSessionId)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    entry.sessionId == currentSessionId
                                        ? Color.accentColor.opacity(0.15)
                                        : Color.clear)
                        }
                        .buttonStyle(.plain)
                    }
                    if entries.isEmpty {
                        Text("暂无会话")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 14)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(width: min(310, UIScreen.main.bounds.width * 0.82))
        .frame(maxHeight: .infinity)
        .background(Color(UIColor.systemBackground))
        .shadow(color: .black.opacity(0.3), radius: 12, x: 4)
        .gesture(
            DragGesture(minimumDistance: 20)
                .onEnded { value in
                    if value.translation.width < -45,
                       abs(value.translation.width)
                           > abs(value.translation.height) * 1.5 {
                        closeDrawer()
                    }
                })
    }

    @ViewBuilder
    private func drawerHostRow(_ host: ComputerHost) -> some View {
        let isCurrent = host.id == connection.host.id
        let attention = appState.attention.counts[host.id] ?? 0
        Button {
            guard !isCurrent else { closeDrawer(); return }
            // Pop the terminal first, then switch the detail screen
            // to the other node (unpaired nodes show the PIN form).
            closeDrawer()
            presentationMode.wrappedValue.dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                onSwitchHost(host)
            }
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(host.isOnline ? Color.green : Color.gray)
                    .frame(width: 9, height: 9)
                Text(host.name)
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .lineLimit(1)
                if attention > 0 {
                    Text("\(attention) 待处理")
                        .font(.caption2.bold())
                        .foregroundColor(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.orange)
                        .cornerRadius(8)
                }
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.caption.bold())
                        .foregroundColor(.accentColor)
                } else if PairingStore.load(for: host) == nil {
                    Image(systemName: "lock")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isCurrent ? Color.accentColor.opacity(0.12) : Color.clear)
            .opacity(host.isOnline ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!host.isOnline)
    }
}

/// One attached terminal: banners + SwiftTerm view.
private struct TerminalPage: View {
    @StateObject private var controller: TerminalController
    @Binding var fontSize: Double

    init(sessionId: String, connection: HostConnection,
         fontSize: Binding<Double>) {
        _controller = StateObject(wrappedValue: TerminalController(
            sessionId: sessionId, connection: connection))
        _fontSize = fontSize
    }

    var body: some View {
        VStack(spacing: 0) {
            if let problem = controller.connectionProblem {
                banner(problem, color: .red)
            } else if let closedReason = controller.closedReason {
                banner("会话已结束（\(closedText(closedReason))）", color: .orange)
            } else if let attachError = controller.attachError {
                HStack {
                    Text(attachError).font(.caption)
                    Spacer()
                    Button("重试") { controller.retryAttach() }
                        .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.2))
            } else if controller.controllerKind != "you" {
                HStack {
                    Text(controllerText)
                        .font(.caption)
                    Spacer()
                    Button("接管尺寸") { controller.takeControl() }
                        .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.yellow.opacity(0.2))
            }
            TerminalRepresentable(controller: controller, fontSize: fontSize)
                .ignoresSafeArea(.container, edges: .bottom)
        }
        .onAppear { controller.start() }
        .onDisappear { controller.stop() }
    }

    private var controllerText: String {
        switch controller.controllerKind {
        case "desktop":
            return "终端尺寸由主机桌面控制"
        case "browser":
            return "终端尺寸由 \(controller.controllerName ?? "其他设备") 控制"
        case "none":
            return "终端尺寸无人控制"
        default:
            return "终端尺寸由其他端控制"
        }
    }

    private func closedText(_ reason: String) -> String {
        switch reason {
        case "exited": return "进程已退出"
        case "stopped": return "已停止"
        case "archived": return "已归档"
        default: return reason
        }
    }

    private func banner(_ text: String, color: SwiftUI.Color) -> some View {
        Text(text)
            .font(.caption)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(color.opacity(0.2))
    }
}

/// SwiftTerm view host. Rebuilds the TerminalView when the controller
/// bumps `generation` (snapshot replay into a fresh emulator).
private struct TerminalRepresentable: UIViewRepresentable {
    @ObservedObject var controller: TerminalController
    var fontSize: Double

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> TerminalContainerView {
        let container = TerminalContainerView()
        context.coordinator.attach(to: container)
        return container
    }

    func updateUIView(_ container: TerminalContainerView, context: Context) {
        context.coordinator.fontSize = fontSize
        context.coordinator.syncGeneration(container)
        context.coordinator.applyFont(container)
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        private let controller: TerminalController
        private var generation = -1
        var fontSize: Double = 13

        func applyFont(_ container: TerminalContainerView) {
            guard let terminal = container.terminalView else { return }
            let font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular)
            if terminal.font.pointSize != font.pointSize {
                terminal.font = font
            }
        }

        init(controller: TerminalController) {
            self.controller = controller
        }

        func attach(to container: TerminalContainerView) {
            syncGeneration(container)
        }

        func syncGeneration(_ container: TerminalContainerView) {
            guard generation != controller.generation else { return }
            generation = controller.generation
            let wasFirstResponder = container.terminalView?.isFirstResponder ?? false
            let terminal = TerminalView(
                frame: container.bounds,
                font: UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular))
            terminal.terminalDelegate = self
            terminal.nativeBackgroundColor = .black
            terminal.nativeForegroundColor = .white
            terminal.inputAccessoryView = ShortcutBar(
                terminalView: terminal,
                send: { [weak controller] data in controller?.input(data) })
            container.install(terminal)
            controller.terminalView = terminal
            if wasFirstResponder || generation == 0 {
                DispatchQueue.main.async { terminal.becomeFirstResponder() }
            }
        }

        // MARK: TerminalViewDelegate

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            controller.sizeChanged(cols: newCols, rows: newRows)
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            controller.input(Data(data))
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) {
                UIApplication.shared.open(url)
            }
        }
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {
            UIPasteboard.general.string = String(decoding: content, as: UTF8.self)
        }
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

private final class TerminalContainerView: UIView {
    private(set) var terminalView: TerminalView?

    func install(_ terminal: TerminalView) {
        terminalView?.removeFromSuperview()
        terminalView = terminal
        terminal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.leadingAnchor.constraint(equalTo: leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminal.topAnchor.constraint(equalTo: topAnchor),
            terminal.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        backgroundColor = .black
    }
}

/// Shortcut bar above the soft keyboard: Esc, Tab, Ctrl (one-shot
/// modifier via SwiftTerm's controlModifier), arrows, Ctrl+C,
/// keyboard dismiss.
private final class ShortcutBar: UIView {
    private weak var terminalView: TerminalView?
    private let send: (Data) -> Void
    private var ctrlButton: UIButton?

    init(terminalView: TerminalView, send: @escaping (Data) -> Void) {
        self.terminalView = terminalView
        self.send = send
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 44))
        backgroundColor = UIColor.secondarySystemBackground
        autoresizingMask = .flexibleWidth

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])

        stack.addArrangedSubview(button("Esc") { [weak self] in
            self?.send(Data([0x1B]))
        })
        stack.addArrangedSubview(button("Tab") { [weak self] in
            self?.send(Data([0x09]))
        })
        let ctrl = button("Ctrl") { [weak self] in
            guard let self, let terminalView = self.terminalView else { return }
            terminalView.controlModifier.toggle()
            self.refreshCtrl()
        }
        ctrlButton = ctrl
        stack.addArrangedSubview(ctrl)
        stack.addArrangedSubview(button("←") { [weak self] in
            self?.send(Data("\u{1B}[D".utf8))
        })
        stack.addArrangedSubview(button("↑") { [weak self] in
            self?.send(Data("\u{1B}[A".utf8))
        })
        stack.addArrangedSubview(button("↓") { [weak self] in
            self?.send(Data("\u{1B}[B".utf8))
        })
        stack.addArrangedSubview(button("→") { [weak self] in
            self?.send(Data("\u{1B}[C".utf8))
        })
        stack.addArrangedSubview(button("^C") { [weak self] in
            self?.send(Data([0x03]))
        })
        stack.addArrangedSubview(button("⌄") { [weak self] in
            self?.terminalView?.resignFirstResponder()
        })

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(ctrlReset),
            name: .terminalViewControlModifierReset,
            object: terminalView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func ctrlReset() {
        refreshCtrl()
    }

    private func refreshCtrl() {
        let active = terminalView?.controlModifier ?? false
        ctrlButton?.backgroundColor = active
            ? UIColor.systemBlue
            : UIColor.tertiarySystemBackground
        ctrlButton?.setTitleColor(active ? .white : .label, for: .normal)
    }

    private func button(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.titleLabel?.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
        button.backgroundColor = UIColor.tertiarySystemBackground
        button.layer.cornerRadius = 6
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }
}
