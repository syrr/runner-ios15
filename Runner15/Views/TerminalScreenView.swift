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
        VStack(spacing: 0) {
            titleBar
            ZStack(alignment: .leading) {
                if let connection, let sessionId {
                    TerminalPage(sessionId: sessionId,
                                 connection: connection,
                                 fontSize: $fontSize)
                        .id("\(connection.host.id)/\(sessionId)")
                } else {
                    Color.black
                }

                // Left-edge swipe target to pull the drawer out.
                // Narrow so terminal scrolling/selection elsewhere
                // is untouched.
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

                // Drawer stays in the hierarchy and slides via
                // offset; scrim fades. Kept very light (with no
                // drawer shadow) so drawer + terminal read as
                // one flat surface, not two stacked layers.
                Color.black.opacity(drawerOpen ? 0.12 : 0)
                    .allowsHitTesting(drawerOpen)
                    .onTapGesture { closeDrawer() }
                drawer
                    .offset(x: drawerOpen
                            ? 0 : -(UIScreen.main.bounds.width * 0.78 + 24))
                    .allowsHitTesting(drawerOpen)
            }
        }
        .background(Color(UIColor.systemBackground))
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    /// Own title bar (the terminal is an overlay, not a pushed
    /// page, so there is no navigation bar): drawer toggle,
    /// session title + host, close.
    private var titleBar: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeOut(duration: 0.25)) {
                    drawerOpen.toggle()
                }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 17))
            }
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
            Button {
                model.closeTerminal()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.red)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(Color(UIColor.systemBackground))
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private func closeDrawer() {
        withAnimation(.easeOut(duration: 0.25)) { drawerOpen = false }
    }

    // MARK: Drawer (same accordion as home)

    private var drawer: some View {
        VStack(alignment: .leading, spacing: 0) {
            AccordionView(model: model,
                          hideFirstNodeTopSeparator: true) { host, sessionId in
                model.openSession(host: host, sessionId: sessionId)
                closeDrawer()
            }
            .listStyle(.plain)
        }
        .padding(.top, 8)
        .frame(width: UIScreen.main.bounds.width * 0.78)
        .frame(maxHeight: .infinity)
        .background(Color(UIColor.systemBackground))
        // No elevation shadow: hairline edge only, same flat
        // treatment as the title bar's bottom divider.
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color(UIColor.separator))
                .frame(width: 0.5)
        }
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
    @StateObject private var voice = VoiceInputController()
    @ObservedObject private var modelStore = VoiceModelStore.shared
    @Binding var fontSize: Double
    @AppStorage("voiceDirectSend") private var directSend = true
    @AppStorage("voicePunctuation") private var punctuation = true
    @AppStorage("voiceRemoveFillers") private var removeFillers = true
    /// Last input method the user chose (voice vs text),
    /// persisted across sessions and app launches: opening or
    /// switching a session restores it, never auto-switches.
    /// Only the mic/keyboard buttons change it (plus the
    /// explicit voice-confirm-in-draft setting).
    @AppStorage("lastInputTextMode") private var textMode = false
    @State private var draft = ""
    @State private var showModelGuide = false
    @FocusState private var draftFocused: Bool

    init(sessionId: String, connection: HostConnection,
         fontSize: Binding<Double>) {
        _controller = StateObject(wrappedValue: TerminalController(
            sessionId: sessionId, connection: connection))
        _fontSize = fontSize
    }

    /// Status banners float translucent over the TUI instead of
    /// taking layout height, so reconnects don't resize/jitter
    /// the terminal grid.
    @ViewBuilder
    private var bannerOverlay: some View {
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
            .background(Color.red.opacity(0.35))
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
            .background(Color.yellow.opacity(0.35))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            terminalStack
            if !controller.isStopped {
                shortcutRow
                bottomBar
            }
        }
        .sheet(isPresented: $showModelGuide) {
            modelDownloadSheet
        }
        .alert("语音输入", isPresented: Binding(
            get: { voice.errorMessage != nil },
            set: { if !$0 { voice.errorMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(voice.errorMessage ?? "")
        }
    }

    private var terminalStack: some View {
        ZStack {
            TerminalRepresentable(controller: controller, fontSize: fontSize,
                                 keyboardEnabled: false,
                                 onFontSizeChange: { fontSize = $0 })
            if controller.isStopped {
                stoppedCard
            } else if controller.loadingSnapshot {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("加载中…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(16)
                .background(Color(.systemBackground).opacity(0.85))
                .cornerRadius(12)
            }
        }
        .overlay(alignment: .top) { bannerOverlay }
        // Recognition strip floats over the terminal's bottom
        // edge, never taking layout height: in the VStack it
        // shrank the terminal on press, firing a viewport
        // resize + host redraw (visible jitter), and again on
        // release.
        .overlay(alignment: .bottom) {
            if !controller.isStopped,
               voice.isRecording || voice.phase == .finishing {
                recognitionStrip
            }
        }
        .onAppear {
            controller.start()
            // Restoring text mode means restoring its keyboard,
            // not just the draft bar. Voice mode raises no
            // keyboard: terminal tap cannot raise it (empty
            // inputView), so nothing auto-switches either way.
            if textMode, !controller.isStopped {
                DispatchQueue.main.async { draftFocused = true }
            }
        }
        .onDisappear {
            voice.abort()
            controller.stop()
        }
    }

    // MARK: Voice / text bottom bar

    /// One-line strip while holding: the live transcript takes
    /// the whole line, waveform overlaid behind it. State hints
    /// （松手发送/上滑取消） live on the button, not here.
    /// Hidden otherwise.
    private var recognitionStrip: some View {
        ZStack {
            HStack(spacing: 3) {
                ForEach(Array(voice.levels.enumerated()), id: \.offset) {
                    _, level in
                    Capsule()
                        .fill(Color.green.opacity(0.35))
                        .frame(width: 3,
                               height: max(3, CGFloat(level) * 26))
                }
            }
            .frame(maxWidth: .infinity)
            Text(voice.transcript.isEmpty
                 ? "正在识别…" : voice.transcript)
                .font(.subheadline)
                .foregroundColor(voice.cancelArmed ? .red : .primary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
        }
        .frame(height: 34)
        .background(Color(UIColor.systemBackground).opacity(0.88))
        .allowsHitTesting(false)
    }

    private var shortcutRow: some View {
        HStack(spacing: 6) {
            shortcutKey("Esc", Data([0x1B]))
            shortcutKey("Tab", Data([0x09]))
            shortcutKey("←", Data("\u{1B}[D".utf8))
            shortcutKey("↑", Data("\u{1B}[A".utf8))
            shortcutKey("↓", Data("\u{1B}[B".utf8))
            shortcutKey("→", Data("\u{1B}[C".utf8))
            shortcutKey("^C", Data([0x03]))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(UIColor.secondarySystemBackground))
    }

    private func shortcutKey(_ title: String, _ data: Data) -> some View {
        Button(title) { controller.input(data) }
            .font(.system(size: 13, weight: .medium, design: .monospaced))
            .foregroundColor(.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .background(Color(UIColor.tertiarySystemBackground))
            .cornerRadius(6)
    }

    @ViewBuilder
    private var bottomBar: some View {
        if textMode {
            HStack(spacing: 10) {
                Button {
                    textMode = false
                    draftFocused = false
                } label: {
                    Image(systemName: "mic.fill").font(.system(size: 18))
                }
                TextField("输入文字…", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .focused($draftFocused)
                    .submitLabel(.send)
                    .onSubmit { sendDraft() }
                Button("发送") { sendDraft() }
                    .disabled(draft.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(UIColor.systemBackground))
        } else {
            HStack(spacing: 10) {
                holdToTalkButton
                Button {
                    textMode = true
                    DispatchQueue.main.async { draftFocused = true }
                } label: {
                    Image(systemName: "keyboard").font(.system(size: 20))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(UIColor.systemBackground))
        }
    }

    private var holdToTalkButton: some View {
        Text(voiceButtonTitle)
            .font(.system(size: 15, weight: .medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(voice.isRecording
                        ? (voice.cancelArmed ? Color.red : Color.green)
                        : Color(UIColor.tertiarySystemBackground))
            .foregroundColor(voice.isRecording ? .white : .primary)
            .cornerRadius(10)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !voice.isRecording
                            && voice.phase == .idle {
                            startVoice()
                        }
                        voice.setCancelArmed(
                            value.translation.height < -60)
                    }
                    .onEnded { value in
                        let cancelled = value.translation.height < -60
                        voice.finish(cancelled: cancelled) { text in
                            handleVoiceResult(text)
                        }
                    })
    }

    private var voiceButtonTitle: String {
        switch modelStore.state {
        case .downloading(let progress):
            return "🎙 模型下载中 \(Int(progress * 100))%"
        case .ready:
            if voice.phase == .awaitingPermission {
                return "等待麦克风授权…"
            }
            if voice.phase == .finishing { return "识别中…" }
            return voice.isRecording
                ? (voice.cancelArmed
                   ? "松手取消" : "🎙 松手发送 · 上滑取消")
                : "🎙 按住说话"
        default:
            return "🎙 按住说话"
        }
    }

    /// First-hold guidance + live download progress (bytes,
    /// source, elapsed). A dead source shows frozen bytes and
    /// rotates within ~20 s; cancel keeps the .part for resume.
    private var modelDownloadSheet: some View {
        NavigationView {
            VStack(spacing: 16) {
                Image(systemName: "mic.circle")
                    .font(.system(size: 44))
                    .foregroundColor(.green)
                Text("SenseVoice 本地识别模型约 239 MB，下载后离线可用。可在设置中管理。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                switch modelStore.state {
                case .downloading(let progress):
                    ProgressView(value: progress)
                    Text(modelStore.statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button("取消下载", role: .destructive) {
                        modelStore.cancelDownload()
                    }
                case .ready:
                    Text("模型已下载，可以按住说话了。")
                        .foregroundColor(.green)
                    Button("完成") { showModelGuide = false }
                case .failed(let message):
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                    Button("重新下载") { modelStore.download() }
                case .missing:
                    Button("下载（约 239 MB）") {
                        modelStore.download()
                    }
                    .font(.headline)
                }
                Spacer()
            }
            .padding(24)
            .navigationTitle("语音模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showModelGuide = false }
                }
            }
        }
    }

    private func startVoice() {
        modelStore.refreshState()
        guard modelStore.isReady else {
            showModelGuide = true
            return
        }
        voice.start(punctuation: punctuation,
                    removeFillers: removeFillers)
    }

    private func handleVoiceResult(_ text: String) {
        guard !text.isEmpty else { return }
        if directSend {
            controller.input(Data((text + "\r").utf8))
        } else {
            draft = text
            textMode = true
            DispatchQueue.main.async { draftFocused = true }
        }
    }

    private func sendDraft() {
        guard !draft.isEmpty else { return }
        controller.input(Data((draft + "\r").utf8))
        draft = ""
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
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(color.opacity(0.35))
    }
}

/// Terminal that never takes first responder from a content tap.
/// SwiftTerm's singleTap calls becomeFirstResponder() whenever it
/// is not already first responder; an empty inputView alone did
/// not stop the full keyboard switching in on device (the tap
/// still stole first responder from the voice bar / draft field,
/// and the system then presented its keyboard for the terminal).
/// Gating canBecomeFirstResponder makes a content tap a no-op for
/// input: voice stays voice, text draft keeps its keyboard. The
/// coordinator temporarily allows it only for long-press /
/// double-tap selection, where the edit menu needs first
/// responder, always with the empty input view installed.
private final class RunnerTerminalView: TerminalView {
    var allowsFirstResponder = false
    override var canBecomeFirstResponder: Bool {
        allowsFirstResponder
    }
}

/// SwiftTerm view host. Rebuilds the TerminalView when the controller
/// bumps `generation` (snapshot replay into a fresh emulator).
private struct TerminalRepresentable: UIViewRepresentable {
    @ObservedObject var controller: TerminalController
    var fontSize: Double
    /// Voice-first UI: the terminal never raises the keyboard by
    /// itself; text entry goes through the bottom bar.
    var keyboardEnabled: Bool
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
        context.coordinator.keyboardEnabled =
            keyboardEnabled && !controller.isStopped
        context.coordinator.syncGeneration(container)
        context.coordinator.applyFont(container)
        context.coordinator.applyInputMode(container)
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate,
        UIGestureRecognizerDelegate {
        private let controller: TerminalController
        private var generation = -1
        var fontSize: Double = 13
        var keyboardEnabled = false
        var onFontSizeChange: ((Double) -> Void)?
        // Two-finger gesture arbitration: whichever signal moves
        // first wins — scale change = pinch font, same-direction
        // translation = scrollback pan.
        private enum TwoFingerMode { case undecided, pinch, scroll }
        private var twoFingerMode: TwoFingerMode = .undecided
        private var pinchBase: Double?
        private var scrollRemainder: CGFloat = 0
        // Recognizers we install, kept to arbitrate simultaneity.
        private weak var pinchGesture: UIPinchGestureRecognizer?
        private weak var twoFingerPanGesture: UIPanGestureRecognizer?
        private weak var altScreenPanGesture: UIPanGestureRecognizer?
        private weak var longPressObserver: UILongPressGestureRecognizer?
        private weak var tapObserver: UITapGestureRecognizer?
        private weak var doubleTapObserver: UITapGestureRecognizer?
        private weak var tripleTapObserver: UITapGestureRecognizer?
        // Keyboard suppression for long-press selection: SwiftTerm's
        // inputView/inputAccessoryView are public but not open, so
        // suppression swaps them on the instance instead of a
        // subclass override.
        private var keyboardSuppressed = false
        private var shortcutBar: ShortcutBar?
        private let emptyInputView = UIView(frame: .zero)
        private var arrowRemainder: CGFloat = 0
        /// Wheel lines coalesced over 40ms: a drag otherwise
        /// fires dozens of input requests per second.
        private var pendingWheelLines = 0
        private var wheelFlush: DispatchWorkItem?
        private var altPanTravel = CGPoint.zero
        private var altPanHorizontal = false

        func applyFont(_ container: TerminalContainerView) {
            guard let terminal = container.terminalView else { return }
            let font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular)
            if terminal.font.pointSize != font.pointSize {
                terminal.font = font
            }
        }

        /// Single owner of the terminal's input view. Idempotent:
        /// voice levels re-run updateUIView at audio-buffer rate,
        /// so only reload input views on an actual change. Never
        /// resigns first responder — selection/copy menu needs it,
        /// and with the empty input view there is no keyboard to
        /// dismiss.
        func applyInputMode(_ container: TerminalContainerView) {
            guard let terminal = container.terminalView else { return }
            applyInputMode(to: terminal)
        }

        private func applyInputMode(to terminal: TerminalView) {
            if keyboardEnabled && !keyboardSuppressed {
                if terminal.inputView != nil
                    || terminal.inputAccessoryView !== shortcutBar {
                    terminal.inputView = nil
                    terminal.inputAccessoryView = shortcutBar
                    if terminal.isFirstResponder {
                        terminal.reloadInputViews()
                    }
                }
            } else if terminal.inputView !== emptyInputView
                        || terminal.inputAccessoryView != nil {
                terminal.inputView = emptyInputView
                terminal.inputAccessoryView = nil
                if terminal.isFirstResponder {
                    terminal.reloadInputViews()
                }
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
            let terminal = RunnerTerminalView(
                frame: container.bounds,
                font: UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular))
            terminal.terminalDelegate = self
            terminal.nativeBackgroundColor = .black
            terminal.nativeForegroundColor = .white
            // No mouse reporting: agent TUIs enable mouse mode, and
            // with reporting on, every drag is forwarded as a mouse
            // drag, so the TUI selects text instead of the view
            // scrolling. Off, single-finger drag scrolls the
            // scrollback and selection is long-press / double-tap.
            terminal.allowMouseReporting = false
            keyboardSuppressed = false
            shortcutBar = ShortcutBar(
                terminalView: terminal,
                send: { [weak controller] data in controller?.input(data) })
            // Voice-first: install the empty input view up front.
            // SwiftTerm becomes first responder on tap; with the
            // system input view that raised the keyboard, then a
            // SwiftUI update resigned it — keyboard flashed up and
            // dropped back to the voice bar. Suppressed from the
            // start, a tap never raises it; text entry stays on
            // the bottom bar's explicit keyboard button.
            applyInputMode(to: terminal)
            container.install(terminal)
            controller.terminalView = terminal
            installGestures(on: terminal)
            _ = wasFirstResponder
        }

        // MARK: Gestures: pinch (font), pans (scroll)

        private func installGestures(on terminal: TerminalView) {
            // Our single-finger pan owns scrolling (scrollback
            // locally, wheel events in full-screen TUIs); the
            // scroll view's own pan only competes with it.
            terminal.panGestureRecognizer.isEnabled = false
            let pinch = UIPinchGestureRecognizer(
                target: self, action: #selector(handlePinch(_:)))
            pinch.delegate = self
            terminal.addGestureRecognizer(pinch)
            pinchGesture = pinch
            let pan = UIPanGestureRecognizer(
                target: self, action: #selector(handleTwoFingerPan(_:)))
            pan.minimumNumberOfTouches = 2
            pan.maximumNumberOfTouches = 2
            pan.delegate = self
            terminal.addGestureRecognizer(pan)
            twoFingerPanGesture = pan
            let singlePan = UIPanGestureRecognizer(
                target: self, action: #selector(handleSingleFingerPan(_:)))
            singlePan.maximumNumberOfTouches = 1
            singlePan.delegate = self
            terminal.addGestureRecognizer(singlePan)
            altScreenPanGesture = singlePan
            // Long-press selection must not raise/hide the keyboard.
            // Ours fires before SwiftTerm's 0.7s long-press; if the
            // keyboard is hidden, suppress it for the menu/selection.
            // A later tap clears suppression and raises it.
            let longPress = UILongPressGestureRecognizer(
                target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.45
            longPress.delegate = self
            terminal.addGestureRecognizer(longPress)
            longPressObserver = longPress
            let tap = UITapGestureRecognizer(
                target: self, action: #selector(handleTap(_:)))
            tap.delegate = self
            terminal.addGestureRecognizer(tap)
            tapObserver = tap
            // Double/triple-tap word/line selection shows the edit
            // menu without becoming first responder in SwiftTerm;
            // allow + take it (empty input view, no keyboard) so
            // Copy/Paste keep working.
            for taps in [2, 3] {
                let multi = UITapGestureRecognizer(
                    target: self,
                    action: #selector(handleSelectionTap(_:)))
                multi.numberOfTapsRequired = taps
                multi.delegate = self
                terminal.addGestureRecognizer(multi)
                if taps == 2 { doubleTapObserver = multi }
                else { tripleTapObserver = multi }
            }
        }

        @objc private func handleLongPress(
            _ gesture: UILongPressGestureRecognizer
        ) {
            guard gesture.state == .began,
                  let terminal = gesture.view as? RunnerTerminalView,
                  !terminal.isFirstResponder
            else { return }
            // Allow first responder (for SwiftTerm's menu) with an
            // empty input view: selection without the keyboard.
            // Ours fires at 0.45s, before SwiftTerm's 0.7s
            // long-press calls becomeFirstResponder().
            keyboardSuppressed = true
            terminal.allowsFirstResponder = true
            applyInputMode(to: terminal)
        }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended,
                  let terminal = gesture.view as? RunnerTerminalView
            else { return }
            // A content tap must never switch input method: with
            // allowsFirstResponder false SwiftTerm's singleTap
            // becomeFirstResponder() is refused, so voice mode
            // keeps the voice bar and text mode keeps the draft
            // keyboard. If selection had temporarily allowed it,
            // hand first responder back after SwiftTerm's own tap
            // handling (clear selection / hide menu) has run —
            // its singleTap waits for double-tap to fail, hence
            // the delay — unless a selection is still active.
            guard terminal.allowsFirstResponder else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                [weak self, weak terminal] in
                guard let self, let terminal,
                      !terminal.selection.active else { return }
                terminal.allowsFirstResponder = false
                self.keyboardSuppressed = false
                if terminal.isFirstResponder {
                    terminal.resignFirstResponder()
                }
                self.applyInputMode(to: terminal)
            }
        }

        @objc private func handleSelectionTap(
            _ gesture: UITapGestureRecognizer
        ) {
            guard gesture.state == .ended,
                  let terminal = gesture.view as? RunnerTerminalView
            else { return }
            keyboardSuppressed = true
            terminal.allowsFirstResponder = true
            applyInputMode(to: terminal)
            if !terminal.isFirstResponder {
                terminal.becomeFirstResponder()
            }
        }

        func gestureRecognizerShouldBegin(
            _ gestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === altScreenPanGesture,
                  let terminal = gestureRecognizer.view as? TerminalView
            else { return true }
            // Selection drag-extend wins over scrolling. Otherwise
            // disable SwiftTerm's own pan recognizers (mouse pan
            // installed when the TUI enables mouse mode, selection
            // pan left over from an earlier selection): with
            // exclusive recognition they race ours and can win,
            // silently eating the drag.
            let selectionActive = terminal.selection.active
            for recognizer in terminal.gestureRecognizers ?? []
            where recognizer is UIPanGestureRecognizer
                && recognizer !== altScreenPanGesture
                && recognizer !== twoFingerPanGesture
                && recognizer !== terminal.panGestureRecognizer {
                recognizer.isEnabled = selectionActive
            }
            return !selectionActive
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            // Pinch + two-finger pan run together (arbitrated by
            // TwoFingerMode); the tap/long-press observers only
            // watch, so they run alongside SwiftTerm's own. Every
            // other pair is exclusive so a drag is never both a
            // scroll and a selection.
            if gestureRecognizer === tapObserver
                || other === tapObserver
                || gestureRecognizer === doubleTapObserver
                || other === doubleTapObserver
                || gestureRecognizer === tripleTapObserver
                || other === tripleTapObserver
                || gestureRecognizer === longPressObserver
                || other === longPressObserver {
                return true
            }
            let pair: Set<ObjectIdentifier> = [
                ObjectIdentifier(gestureRecognizer),
                ObjectIdentifier(other),
            ]
            guard let pinch = pinchGesture,
                  let pan = twoFingerPanGesture else { return false }
            return pair == [ObjectIdentifier(pinch),
                            ObjectIdentifier(pan)]
        }

        /// Vertical drag in a full-screen TUI as scrolling: fingers
        /// down reveals older content, up returns. Agent TUIs
        /// scroll on mouse wheel ticks (arrow keys just move their
        /// input cursor/history), so send SGR wheel events
        /// directly. Not gated on the emulator's mouseMode: the
        /// snapshot replay may not restore the mode the app set on
        /// the host, while the app itself still expects wheel
        /// input. `points` is accumulated drag distance; returns
        /// the sub-line remainder for the next event.
        private func sendScrollLines(points: CGFloat,
                                     lineHeight: CGFloat,
                                     terminal: TerminalView) -> CGFloat {
            let lines = Int(points / lineHeight)
            guard lines != 0 else { return points }
            let capped = max(-10, min(10, lines))
            pendingWheelLines += capped
            if wheelFlush == nil {
                let emulator = terminal.getTerminal()
                let cols = emulator.cols
                let rows = emulator.rows
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.wheelFlush = nil
                    let total = self.pendingWheelLines
                    self.pendingWheelLines = 0
                    guard total != 0 else { return }
                    // Wheel up = 64, wheel down = 65, at center.
                    let button = total > 0 ? 64 : 65
                    let sequence = "\u{1B}[<\(button);\(cols / 2 + 1);\(rows / 2 + 1)M"
                    self.controller.input(Data(String(
                        repeating: sequence,
                        count: min(abs(total), 60)).utf8))
                }
                wheelFlush = work
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.04, execute: work)
            }
            return points - CGFloat(lines) * lineHeight
        }

        /// Route dragged lines: full-screen TUI (alternate buffer,
        /// or no scrollback after snapshot replay) gets wheel
        /// events; otherwise scroll the local scrollback. Positive
        /// lines = fingers down = reveal older content.
        private func applyDragLines(_ lines: Int,
                                    terminal: TerminalView) {
            guard lines != 0 else { return }
            let fullScreen = terminal.getTerminal()
                .isCurrentBufferAlternate
                || terminal.contentSize.height
                    <= terminal.bounds.height + 1
            if fullScreen {
                _ = sendScrollLines(
                    points: CGFloat(lines)
                        * max(terminal.font.lineHeight, 1),
                    lineHeight: max(terminal.font.lineHeight, 1),
                    terminal: terminal)
            } else if lines > 0 {
                terminal.scrollUp(lines: lines)
            } else {
                terminal.scrollDown(lines: -lines)
            }
        }

        @objc private func handleSingleFingerPan(
            _ gesture: UIPanGestureRecognizer
        ) {
            guard let terminal = gesture.view as? TerminalView else { return }
            switch gesture.state {
            case .began:
                arrowRemainder = 0
                altPanTravel = .zero
                altPanHorizontal = false
            case .changed:
                let translation = gesture.translation(in: terminal)
                gesture.setTranslation(.zero, in: terminal)
                altPanTravel.x += translation.x
                altPanTravel.y += translation.y
                if !altPanHorizontal,
                   abs(altPanTravel.x) > abs(altPanTravel.y),
                   abs(altPanTravel.x) > 12 {
                    altPanHorizontal = true
                }
                guard !altPanHorizontal else { return }
                let lineHeight = max(terminal.font.lineHeight, 1)
                arrowRemainder += translation.y
                let lines = Int(arrowRemainder / lineHeight)
                if lines != 0 {
                    arrowRemainder -= CGFloat(lines) * lineHeight
                    applyDragLines(lines, terminal: terminal)
                }
            case .ended:
                // Fling: carry a slice of the release velocity.
                if !altPanHorizontal {
                    let lineHeight = max(terminal.font.lineHeight, 1)
                    let velocity = gesture.velocity(in: terminal).y
                    let fling = Int(velocity / lineHeight * 0.15)
                    applyDragLines(max(-30, min(30, fling)),
                                   terminal: terminal)
                }
                arrowRemainder = 0
                altPanTravel = .zero
                altPanHorizontal = false
            case .cancelled, .failed:
                arrowRemainder = 0
                altPanTravel = .zero
                altPanHorizontal = false
            default:
                break
            }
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
                let lineHeight = max(terminal.font.lineHeight, 1)
                // Full-screen TUI (alternate screen, or no
                // scrollback after snapshot replay) scrolls via
                // wheel events, same as the single-finger drag.
                if terminal.getTerminal().isCurrentBufferAlternate
                    || terminal.contentSize.height
                        <= terminal.bounds.height + 1 {
                    scrollRemainder = sendScrollLines(
                        points: scrollRemainder + translation.y,
                        lineHeight: lineHeight,
                        terminal: terminal)
                    gesture.setTranslation(.zero, in: terminal)
                    return
                }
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
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 36))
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
