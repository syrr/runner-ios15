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
                case .needsPin:
                    self?.attached = false
                    self?.connectionProblem = "需要重新配对"
                case .idle, .connecting, .pairing:
                    self?.connectionProblem = "连接中…"
                }
            }
            .store(in: &cancellables)
    }

    /// Re-attach after a failure, staying on this screen.
    func retryAttach() {
        attachError = nil
        closedReason = nil
        attached = false
        if cols > 0, rows > 0 {
            sizeChanged(cols: cols, rows: rows)
        }
    }

    func start() {
        connection.registerTerminal(session: sessionId, sink: .init(
            onSnapshot: { [weak self] _, cols, rows, data, more, preceding, unfinished in
                self?.handleSnapshot(cols: cols, rows: rows, data: data,
                                     more: more, preceding: preceding,
                                     unfinished: unfinished)
            },
            onOutput: { [weak self] _, data in
                self?.feed(data)
            },
            onResized: { [weak self] _, cols, rows, kind, name in
                self?.handleResized(cols: cols, rows: rows, kind: kind, name: name)
            },
            onClosed: { [weak self] reason in
                self?.closedReason = reason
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
            attach(control: "take")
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

    private func attach(control: String) {
        guard !attached, cols > 0, rows > 0 else { return }
        attached = true
        attachError = nil
        Task {
            do {
                _ = try await connection.request([
                    "type": "attach",
                    "session": sessionId,
                    "cols": max(cols, 20),
                    "rows": max(rows, 8),
                    "control": control,
                    "history": 1000,
                ])
            } catch {
                // During a reconnect the request fails as
                // disconnected; reattachAfterReconnect retries.
                if connection.state == .connected {
                    attachError = "附加终端失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
                }
                attached = false
            }
        }
    }

    /// After the channel reconnects, restore the terminal stream.
    /// Take control back only if we held it before the drop;
    /// otherwise attach without stealing the size.
    private func reattachAfterReconnect() {
        guard wantsAttach, !attached, closedReason == nil else { return }
        attach(control: controllerKind == "you" ? "take" : "ifFree")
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
        guard attached, closedReason == nil else { return }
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
