import Combine
import Foundation
import RunnerCore
import SwiftTerm
import UIKit

/// Drives one attached terminal: attach/snapshot assembly/output,
/// input, resize, controller state. The SwiftTerm view registers
/// itself here; snapshot resync bumps `generation` to rebuild it.
@MainActor
final class TerminalController: ObservableObject {
    @Published private(set) var closedReason: String?
    @Published private(set) var controllerKind: String = "you"
    @Published private(set) var controllerName: String?
    @Published private(set) var generation = 0
    @Published private(set) var attachError: String?
    @Published private(set) var connectionProblem: String?
    /// Session has no live terminal (stopped/error): show the
    /// paused card with a resume button instead of attaching.
    @Published private(set) var isStopped = false
    /// Attach sent, snapshot/resume not landed yet: show a
    /// loading indicator instead of a black terminal.
    @Published private(set) var loadingSnapshot = false
    /// Last stream seq seen (snapshot/output/resized); sent as
    /// attach `resume` after a reconnect when the host supports
    /// terminalResume, so it replays only missed output.
    private var lastSeq = 0
    private var hasContent = false
    @Published private(set) var resuming = false
    @Published private(set) var resumeError: String?
    private var sessionStatus: String?
    /// A non-notRunning attach failure: no automatic retry on
    /// size changes (that looped the error banner); the user
    /// retries explicitly or a reconnect clears it.
    private var attachFailed = false
    /// Resume accepted but the terminal is not live yet; wait for
    /// the next status push instead of showing the stopped card.
    private var awaitingLiveAfterResume = false
    private var cancellables: Set<AnyCancellable> = []

    let sessionId: String
    private let connection: HostConnection
    weak var terminalView: TerminalView?

    private var cols = 0
    private var rows = 0
    private var attached = false
    /// The user is viewing this terminal; re-attach automatically
    /// after a reconnect.
    private var wantsAttach = false
    private var expander = RepExpander()
    private var snapshotBuffer = Data()
    private var snapshotMeta: (cols: Int, rows: Int, preceding: String?, unfinished: Int)?
    private var replayPending = false
    private var queuedOutput: [Data] = []
    private var resizeTask: Task<Void, Never>?

    init(sessionId: String, connection: HostConnection) {
        self.sessionId = sessionId
        self.connection = connection
        connection.$state
            .sink { [weak self] state in
                switch state {
                case .connected:
                    self?.connectionProblem = nil
                    self?.reattachAfterReconnect()
                case .reconnecting:
                    self?.attached = false
                    self?.connectionProblem = "连接断开，正在自动重连…"
                case .failed(let message):
                    self?.attached = false
                    self?.connectionProblem = message
                case .closed:
                    self?.attached = false
                    self?.connectionProblem = "与主机的连接已断开"
                case .paused:
                    self?.attached = false
                    self?.connectionProblem = "主机已暂停远程访问"
                case .needsPin:
                    self?.attached = false
                    self?.connectionProblem = "需要重新配对"
                case .idle, .connecting, .pairing:
                    self?.connectionProblem = "连接中…"
                }
            }
            .store(in: &cancellables)
        connection.$overview
            .sink { [weak self] overview in
                guard let self,
                      let status = overview?.sessions[self.sessionId]?.status
                else { return }
                self.sessionStatusChanged(status)
            }
            .store(in: &cancellables)
    }

    private static func isStoppedStatus(_ status: String) -> Bool {
        status == "stopped" || status == "error"
    }

    /// Overview/status pushes are the authority on whether the
    /// session has a live terminal (spec: paused terminal
    /// correction — never attach a stopped session, attach only
    /// once status leaves stopped/error).
    private func sessionStatusChanged(_ status: String) {
        let previous = sessionStatus
        sessionStatus = status
        if Self.isStoppedStatus(status) {
            if !resuming {
                enterStopped()
            }
        } else if previous.map(Self.isStoppedStatus) ?? isStopped
                    || awaitingLiveAfterResume {
            // Became live (resumed here or on the desktop).
            isStopped = false
            resuming = false
            awaitingLiveAfterResume = false
            resumeError = nil
            closedReason = nil
            attachFailed = false
            if wantsAttach, !attached {
                attach(control: "take")
            }
        }
    }

    private func enterStopped() {
        isStopped = true
        attached = false
        attachError = nil
        attachFailed = false
        loadingSnapshot = false
        lastSeq = 0
        hasContent = false
    }

    /// Resume a stopped session, then wait for the status push
    /// to turn live before attaching (the resume result itself
    /// does not trigger attach, per spec).
    func resume() {
        guard isStopped, !resuming else { return }
        resuming = true
        resumeError = nil
        wantsAttach = true
        Task {
            do {
                _ = try await connection.request([
                    "type": "resume",
                    "session": sessionId,
                    "cols": max(cols, 20),
                    "rows": max(rows, 8),
                ])
                if let status = sessionStatus,
                   !Self.isStoppedStatus(status) {
                    // Status already flipped live before the result.
                    sessionStatusChanged(status)
                }
                // Otherwise stay in resuming until the push;
                // give up after 30s so the card can retry.
                Task {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    guard resuming else { return }
                    resuming = false
                    awaitingLiveAfterResume = false
                    resumeError = "恢复超时：会话状态未变为运行中"
                }
            } catch {
                resuming = false
                awaitingLiveAfterResume = false
                resumeError = "恢复失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            }
        }
    }

    /// Re-attach after a failure, staying on this screen.
    func retryAttach() {
        attachError = nil
        attachFailed = false
        attached = false
        if cols > 0, rows > 0 {
            sizeChanged(cols: cols, rows: rows)
        }
    }

    func start() {
        connection.registerTerminal(session: sessionId, sink: .init(
            onSnapshot: { [weak self] seq, cols, rows, data, more, preceding, unfinished in
                self?.lastSeq = max(self?.lastSeq ?? 0, seq)
                self?.handleSnapshot(cols: cols, rows: rows, data: data,
                                     more: more, preceding: preceding,
                                     unfinished: unfinished)
            },
            onOutput: { [weak self] seq, data in
                self?.lastSeq = max(self?.lastSeq ?? 0, seq)
                self?.feed(data)
            },
            onResized: { [weak self] seq, cols, rows, kind, name in
                self?.lastSeq = max(self?.lastSeq ?? 0, seq)
                self?.handleResized(cols: cols, rows: rows, kind: kind, name: name)
            },
            onClosed: { [weak self] reason in
                guard let self else { return }
                self.closedReason = reason
                // Session stopped mid-view: paused card, no
                // attach retry loop.
                if !self.resuming { self.enterStopped() }
            }))
    }

    func stop() {
        wantsAttach = false
        resizeTask?.cancel()
        if attached {
            connection.send(["type": "detach", "session": sessionId])
            attached = false
        }
        connection.unregisterTerminal(session: sessionId)
    }

    /// Called by the view when its grid size is known/changes.
    func sizeChanged(cols: Int, rows: Int) {
        guard cols >= 10, rows >= 4 else { return }
        let changed = cols != self.cols || rows != self.rows
        self.cols = cols
        self.rows = rows
        if !attached {
            wantsAttach = true
            // Never attach a stopped session or auto-retry a
            // failed attach on layout size changes.
            if !isStopped, !attachFailed {
                attach(control: "take")
            }
        } else if changed {
            resizeTask?.cancel()
            resizeTask = Task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                connection.send([
                    "type": "viewport",
                    "session": sessionId,
                    "cols": max(self.cols, 20),
                    "rows": max(self.rows, 8),
                ])
            }
        }
    }

    private func attach(control: String, resume: Bool = false) {
        guard !attached, cols > 0, rows > 0 else { return }
        attached = true
        attachError = nil
        // Reattach over existing content stays silent (the
        // reconnect banner already says what's happening); the
        // loading card is only for a blank terminal.
        loadingSnapshot = !hasContent
        scheduleAttachWatchdog(control: control, resume: resume)
        var payload: [String: Any] = [
            "type": "attach",
            "session": sessionId,
            "cols": max(cols, 20),
            "rows": max(rows, 8),
            "control": control,
            "history": 1000,
        ]
        // Resume only with content on screen to continue from;
        // the host falls back to a full snapshot when its linger
        // buffer no longer covers our seq.
        if resume, hasContent, lastSeq > 0,
           connection.features.contains("terminalResume") {
            payload["resume"] = lastSeq
        }
        Task {
            do {
                let result = try await connection.request(payload)
                if let result,
                   let object = try? JSONSerialization
                       .jsonObject(with: result) as? [String: Any],
                   object["resumed"] as? Bool == true {
                    // Missed output replays onto the existing
                    // view; no snapshot is coming.
                    loadingSnapshot = false
                }
            } catch {
                loadingSnapshot = false
                attached = false
                if case .host(let code, _)? =
                    error as? HostConnection.CompanionError,
                   code.lowercased() == "notrunning" {
                    // No live terminal: paused card, no retry.
                    // If we just resumed, the terminal may lag
                    // the status push; wait for the next push.
                    if resuming {
                        awaitingLiveAfterResume = true
                    } else {
                        enterStopped()
                    }
                } else if case .timeout? =
                    error as? HostConnection.CompanionError {
                    // Nominally connected but no reply: half-open
                    // channel. Force reconnect; reattach follows.
                    connection.forceReconnect()
                } else if connection.state == .connected {
                    // During a reconnect the request fails as
                    // disconnected; reattachAfterReconnect retries.
                    attachFailed = true
                    attachError = "附加终端失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
                }
            }
        }
    }

    /// A snapshot that never lands (stalled stream) would leave
    /// the loading card up forever; retry the attach once.
    private var attachWatchdog: Task<Void, Never>?
    private var watchdogRetried = false

    private func scheduleAttachWatchdog(control: String, resume: Bool) {
        attachWatchdog?.cancel()
        attachWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled,
                  self.loadingSnapshot, self.attached,
                  self.connection.state == .connected,
                  !self.watchdogRetried else { return }
            self.watchdogRetried = true
            self.attached = false
            self.attach(control: control, resume: resume)
        }
    }

    /// After the channel reconnects, restore the terminal stream.
    /// Take control back only if we held it before the drop;
    /// otherwise attach without stealing the size.
    private func reattachAfterReconnect() {
        attachFailed = false
        guard wantsAttach, !attached, !isStopped else { return }
        attach(control: controllerKind == "you" ? "take" : "ifFree",
               resume: true)
    }

    func takeControl() {
        connection.send([
            "type": "takeControl",
            "session": sessionId,
            "cols": max(cols, 20),
            "rows": max(rows, 8),
        ])
    }

    func input(_ data: Data) {
        guard attached, !isStopped else { return }
        connection.send([
            "type": "input",
            "session": sessionId,
            "data": data.base64EncodedString(),
        ])
    }

    private func feed(_ data: Data) {
        if replayPending || !snapshotBuffer.isEmpty {
            queuedOutput.append(data)
            return
        }
        feedNow(data)
    }

    private func feedNow(_ data: Data) {
        let expanded = expander.feed(data)
        terminalView?.feed(byteArray: ArraySlice([UInt8](expanded)))
    }

    private func handleSnapshot(cols: Int, rows: Int, data: Data, more: Bool,
                                preceding: String?, unfinished: Int) {
        if snapshotBuffer.isEmpty {
            snapshotMeta = (cols, rows, preceding, unfinished)
        }
        snapshotBuffer.append(data)
        guard !more else { return }
        let assembled = snapshotBuffer
        let meta = snapshotMeta
        snapshotBuffer = Data()
        snapshotMeta = nil

        // Fresh emulator for the snapshot, then replay: body first,
        // restore precedingChar, then the unfinished suffix.
        generation += 1
        replayPending = true
        expander.reset()
        let unfinishedLen = min(meta?.unfinished ?? 0, assembled.count)
        let body = assembled.dropLast(unfinishedLen)
        let suffix = assembled.suffix(unfinishedLen)
        // The view rebuilds on generation change; feed on next runloop
        // turn so the new TerminalView exists.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.feedNow(Data(body))
            self.expander.restore(precedingChar: meta?.preceding)
            if !suffix.isEmpty {
                self.feedNow(Data(suffix))
            }
            self.replayPending = false
            self.hasContent = true
            self.loadingSnapshot = false
            self.watchdogRetried = false
            let queued = self.queuedOutput
            self.queuedOutput = []
            for data in queued { self.feedNow(data) }
        }
    }

    private func handleResized(cols: Int, rows: Int, kind: String, name: String?) {
        controllerKind = kind
        controllerName = name
        // The host grid is authoritative while someone else controls;
        // our view keeps its own size and the snapshot/output stream
        // is drawn for the host grid. When we control, sizes match.
    }
}
