import RunnerCore
import SwiftTerm
import SwiftUI
import UIKit

/// Terminal screen: no back button — ☰ (or left-edge swipe) opens
/// the node/session accordion drawer to switch, ✕ closes back to
/// the home accordion. Pinch adjusts font size; screen stays awake.
struct TerminalScreenView: View {
    @ObservedObject var model: AccordionModel
    @AppStorage("terminalFontSize") private var fontSize = 13.0
    @State private var drawerOpen = false

    private var connection: HostConnection? { model.terminalConnection }
    private var sessionId: String? { model.terminalSessionId }

    private var currentTitle: String {
        guard let connection, let sessionId else { return "终端" }
        return connection.overview?.orderedSessions()
            .first { $0.sessionId == sessionId }?.title ?? "终端"
    }

    var body: some View {
        ZStack(alignment: .leading) {
            if let connection, let sessionId {
                TerminalPage(sessionId: sessionId, connection: connection,
                             fontSize: $fontSize)
                    .id("\(connection.host.id)/\(sessionId)")
            } else {
                Color.black.ignoresSafeArea()
            }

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
        .navigationBarBackButtonHidden(true)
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
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(currentTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let host = model.terminalHost {
                        Text(host.name)
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    model.closeTerminal()
                } label: {
                    Image(systemName: "xmark")
                        .foregroundColor(.red)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private func closeDrawer() {
        withAnimation(.easeOut(duration: 0.25)) { drawerOpen = false }
    }

    // MARK: Drawer (same accordion as home)

    private var drawer: some View {
        VStack(alignment: .leading, spacing: 0) {
            AccordionView(model: model) { host, sessionId in
                model.openSession(host: host, sessionId: sessionId)
                closeDrawer()
            }
            .listStyle(.plain)
        }
        .padding(.top, 8)
        .frame(width: UIScreen.main.bounds.width * 0.78)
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
            } else if let attachError = controller.attachError,
                      !controller.isStopped {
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
            ZStack {
                TerminalRepresentable(controller: controller, fontSize: fontSize,
                                     onFontSizeChange: { fontSize = $0 })
                    .ignoresSafeArea(.container, edges: .bottom)
                if controller.isStopped {
                    stoppedCard
                }
            }
        }
        .onAppear { controller.start() }
        .onDisappear { controller.stop() }
    }

    /// Paused/exited card for a session with no live terminal:
    /// no attach attempt, no connection error; resume waits for
    /// the status push to turn live, then attaches.
    private var stoppedCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "pause.circle")
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text("会话已停止")
                .font(.headline)
            if let closedReason = controller.closedReason {
                Text(closedText(closedReason))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if let resumeError = controller.resumeError {
                Text(resumeError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .multilineTextAlignment(.center)
            }
            if controller.resuming {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在恢复…").font(.subheadline)
                }
            } else {
                Button {
                    controller.resume()
                } label: {
                    Text(controller.resumeError == nil ? "恢复会话" : "重试恢复")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 28)
                        .padding(.vertical, 10)
                }
                .background(Color.accentColor)
                .foregroundColor(.white)
                .cornerRadius(10)
            }
        }
        .padding(24)
        .frame(maxWidth: 300)
        .background(Color(UIColor.secondarySystemBackground))
        .cornerRadius(16)
        .shadow(color: .black.opacity(0.35), radius: 16, y: 4)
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
    var onFontSizeChange: (Double) -> Void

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
        context.coordinator.onFontSizeChange = onFontSizeChange
        context.coordinator.syncGeneration(container)
        context.coordinator.applyFont(container)
        if controller.isStopped {
            container.terminalView?.resignFirstResponder()
        }
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate,
        UIGestureRecognizerDelegate {
        private let controller: TerminalController
        private var generation = -1
        var fontSize: Double = 13
        var onFontSizeChange: ((Double) -> Void)?
        // Two-finger gesture arbitration: whichever signal moves
        // first wins — scale change = pinch font, same-direction
        // translation = scrollback pan.
        private enum TwoFingerMode { case undecided, pinch, scroll }
        private var twoFingerMode: TwoFingerMode = .undecided
        private var pinchBase: Double?
        private var scrollRemainder: CGFloat = 0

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
            installTwoFingerGestures(on: terminal)
            if (wasFirstResponder || generation == 0), !controller.isStopped {
                DispatchQueue.main.async { terminal.becomeFirstResponder() }
            }
        }

        // MARK: Two-finger pinch (font) vs pan (scrollback)

        private func installTwoFingerGestures(on terminal: TerminalView) {
            // Keep the scroll view's own pan single-finger so the
            // two-finger pan below is not stolen.
            terminal.panGestureRecognizer.maximumNumberOfTouches = 1
            let pinch = UIPinchGestureRecognizer(
                target: self, action: #selector(handlePinch(_:)))
            pinch.delegate = self
            terminal.addGestureRecognizer(pinch)
            let pan = UIPanGestureRecognizer(
                target: self, action: #selector(handleTwoFingerPan(_:)))
            pan.minimumNumberOfTouches = 2
            pan.maximumNumberOfTouches = 2
            pan.delegate = self
            terminal.addGestureRecognizer(pan)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                pinchBase = fontSize
            case .changed:
                if twoFingerMode == .undecided,
                   abs(gesture.scale - 1) > 0.06 {
                    twoFingerMode = .pinch
                }
                guard twoFingerMode == .pinch, let base = pinchBase
                else { return }
                let size = min(22, max(9,
                    (base * Double(gesture.scale) * 2).rounded() / 2))
                onFontSizeChange?(size)
            case .ended, .cancelled, .failed:
                pinchBase = nil
                if twoFingerMode == .pinch { twoFingerMode = .undecided }
            default:
                break
            }
        }

        @objc private func handleTwoFingerPan(
            _ gesture: UIPanGestureRecognizer
        ) {
            guard let terminal = gesture.view as? TerminalView else { return }
            switch gesture.state {
            case .began:
                scrollRemainder = 0
            case .changed:
                let translation = gesture.translation(in: terminal)
                if twoFingerMode == .undecided,
                   abs(translation.y) > 12,
                   abs(translation.y) > abs(translation.x) {
                    twoFingerMode = .scroll
                }
                guard twoFingerMode == .scroll else { return }
                // Alternate screen (full-screen TUI) has no
                // scrollback; do nothing there rather than
                // injecting wheel/arrow sequences.
                guard !terminal.getTerminal().isCurrentBufferAlternate
                else { return }
                let lineHeight = max(terminal.font.lineHeight, 1)
                scrollRemainder += translation.y
                gesture.setTranslation(.zero, in: terminal)
                let lines = Int(scrollRemainder / lineHeight)
                guard lines != 0 else { return }
                scrollRemainder -= CGFloat(lines) * lineHeight
                // Fingers down reveals history; up returns.
                if lines > 0 {
                    terminal.scrollUp(lines: lines)
                } else {
                    terminal.scrollDown(lines: -lines)
                }
            case .ended, .cancelled, .failed:
                scrollRemainder = 0
                if twoFingerMode == .scroll { twoFingerMode = .undecided }
            default:
                break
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
