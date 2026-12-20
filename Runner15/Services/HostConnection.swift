import CryptoKit
import Foundation
import RunnerCore
import UIKit

/// One live channel to a remote host: relay WebSocket, Noise
/// handshake (PIN pairing or IK reconnect), records, and the
/// companion protocol. Pushes update `overview` and fan out to
/// registered terminal sinks.
@MainActor
final class HostConnection: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case needsPin(message: String?)
        case pairing
        case connected
        /// Channel dropped; retrying with backoff (attempt count).
        case reconnecting(Int)
        case failed(String)
        case closed
        /// Host paused remote access (closing/paused push):
        /// no automatic reconnect until revived explicitly.
        case paused
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var overview: Overview?
    @Published private(set) var welcomeName: String?
    @Published private(set) var features: [String] = []

    let host: ComputerHost
    private let credential: String

    private var socket: URLSessionWebSocketTask?
    private var records: Records?
    private var receiveTask: Task<Void, Never>?
    private var nextRequestId = 1
    private var pending: [Int: CheckedContinuation<Data?, Error>] = [:]
    private var terminalSinks: [String: TerminalSink] = [:]
    private var pairingInFlight: PairedHost?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var stoppedByUser = false
    private var hostPaused = false
    /// Main (foreground) connection only: vibrate when a session
    /// newly needs the person. Follow connections leave this off.
    var hapticsEnabled = false
    /// Follow-only role (badge tracking for a non-expanded node):
    /// reconnect backoff caps at 5min instead of 60s, so a host
    /// that's gone doesn't get knocked on every minute. The pool
    /// flips this on promote/demote.
    var isFollow = false
    private var creditFlushTask: Task<Void, Never>?
    private var lastAttentionCount = 0
    private var lastHapticAt = Date.distantPast

    var attentionCount: Int { overview?.attentionCount ?? 0 }

    var badges: HostBadges {
        guard let overview else { return .zero }
        return HostBadges(orange: overview.orangeBadgeCount,
                          red: overview.errorBadgeCount)
    }

    struct TerminalSink {
        var onSnapshot: (Int, Int, Int, Data, Bool, String?, Int) -> Void
        var onOutput: (Int, Data) -> Void
        var onResized: (Int, Int, Int, String, String?) -> Void
        var onClosed: (String) -> Void
    }

    init(host: ComputerHost, credential: String) {
        self.host = host
        self.credential = credential
    }

    deinit {
        // Popped from navigation for real (pushing a terminal keeps
        // this alive via the host screen's StateObject).
        reconnectTask?.cancel()
        receiveTask?.cancel()
        socket?.cancel(with: .normalClosure, reason: nil)
    }

    var isPaired: Bool { PairingStore.load(for: host) != nil }

    // MARK: Lifecycle

    /// Connects with the saved pairing, or asks for a PIN first.
    /// Network failures retry automatically with backoff until the
    /// screen goes away or the host asks for pairing again.
    func connect() async {
        guard state == .idle || isFailedOrClosed else { return }
        stoppedByUser = false
        hostPaused = false
        reconnectAttempt = 0
        await attemptConnect()
    }

    /// Revive a dead channel right now (foreground return,
    /// pull-to-refresh, promotion from follow): closed/failed
    /// reconnects, a pending backoff is cut short. Live or
    /// in-progress connections (connected/connecting/pairing/
    /// needsPin) are left alone — no gratuitous re-handshake.
    func resumeIfDead() {
        switch state {
        case .idle, .failed, .closed, .paused:
            Task { await connect() }
        case .reconnecting:
            reconnectTask?.cancel()
            reconnectTask = nil
            Task { await attemptConnect() }
        case .connecting, .pairing, .needsPin, .connected:
            break
        }
    }

    private func attemptConnect() async {
        guard let pairing = PairingStore.load(for: host) else {
            state = .needsPin(message: nil)
            return
        }
        if reconnectAttempt == 0 { state = .connecting }
        do {
            let socket = try openSocket()
            var client: ConnectClient
            let frame: Data
            (client, frame) = try ConnectClient.start(
                staticPrivateKey: pairing.clientPrivateKey,
                hostPublicKey: pairing.hostPublicKey)
            try await socket.send(.data(frame))
            let reply = try await receiveFrame(socket)
            let transport = try client.accept(frame: reply)
            try await finishHandshake(socket: socket, transport: transport)
        } catch let error as ChannelError {
            handleChannelError(error, duringPairing: false)
        } catch {
            teardownSocket()
            scheduleReconnect()
        }
    }

    /// Exponential backoff with jitter, capped at 60s for main
    /// connections and 5min for follow-only ones. Keeps retrying
    /// while this connection object lives; pairing problems
    /// (unknownDevice etc.) do not come through here.
    private func scheduleReconnect() {
        guard !stoppedByUser, !hostPaused else { return }
        reconnectAttempt += 1
        state = .reconnecting(reconnectAttempt)
        let attempt = reconnectAttempt
        let cap = isFollow ? 300.0 : 60.0
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            let base = min(cap, pow(2.0, Double(attempt - 1)))
            let delay = base * (0.5 + 0.5 * Double.random(in: 0...1))
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.stoppedByUser else { return }
            await self.attemptConnect()
        }
    }

    /// First pairing (or explicit re-pairing) with the host's PIN.
    /// The new pairing is saved only after the first data frame
    /// (companion welcome) decrypts, per spec.
    func pair(pin: String) async {
        stoppedByUser = false
        reconnectAttempt = 0
        state = .pairing
        do {
            let clientKey = Curve25519.KeyAgreement.PrivateKey()
            let sid = Self.randomBytes(16)
            let scalar = Self.randomBytes(32)
            let socket = try openSocket()
            var client: PairingClient
            let frame: Data
            (client, frame) = try PairingClient.start(
                staticPrivateKey: clientKey.rawRepresentation,
                pin: pin, sid: sid, scalarSource: scalar)
            try await socket.send(.data(frame))
            let reply = try await receiveFrame(socket)
            let deviceName = String(UIDevice.current.name.prefix(21))
            let (transport, finish, hostKey) = try client.finish(
                replyFrame: reply,
                deviceName: deviceName.isEmpty ? "iPhone" : deviceName)
            try await socket.send(.data(finish))
            pairingInFlight = PairedHost(
                clientPrivateKey: clientKey.rawRepresentation,
                hostPublicKey: hostKey,
                hostName: host.name,
                pairedAt: Date())
            try await finishHandshake(socket: socket, transport: transport)
        } catch let error as ChannelError {
            pairingInFlight = nil
            handleChannelError(error, duringPairing: true)
        } catch {
            pairingInFlight = nil
            state = .needsPin(message: "配对失败：\(error.localizedDescription)")
            teardownSocket()
        }
    }

    func disconnect() {
        stoppedByUser = true
        reconnectTask?.cancel()
        reconnectTask = nil
        creditFlushTask?.cancel()
        creditFlushTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        teardownSocket()
        records = nil
        for continuation in pending.values {
            continuation.resume(throwing: CompanionError.disconnected)
        }
        pending = [:]
        if state != .idle { state = .closed }
    }

    private var isFailedOrClosed: Bool {
        switch state {
        case .failed, .closed, .paused: return true
        default: return false
        }
    }

    private func teardownSocket() {
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    private func handleChannelError(_ error: ChannelError, duringPairing: Bool) {
        teardownSocket()
        switch error {
        case .reject(let reason):
            switch reason {
            case "wrongPin":
                state = .needsPin(message: "PIN 不正确，请重试（连续错 5 次会锁定配对）。")
            case "pinLocked":
                state = .needsPin(message: "PIN 输入已被锁定，请在主机 Runner 的设置中解锁后再配对。")
            case "noPin":
                state = .needsPin(message: "主机尚未设置 PIN，请先在主机 Runner 设置 → Remote access 中设置。")
            case "unknownDevice":
                state = .needsPin(message: "主机不认识本设备（可能已被撤销或主机身份已重置）。确认主机指纹后可重新配对。")
            case "busy":
                if duringPairing {
                    state = .failed("主机连接数已满，请稍后再试。")
                } else {
                    scheduleReconnect()
                }
            default:
                state = duringPairing
                    ? .needsPin(message: "配对被主机拒绝（\(reason)）。")
                    : .failed("连接被主机拒绝（\(reason)）。")
            }
        case .badHandshake:
            if duringPairing {
                state = .needsPin(message: "配对握手失败，请重试。")
            } else {
                scheduleReconnect()
            }
        }
    }

    // MARK: Socket + handshake completion

    private func openSocket() throws -> URLSessionWebSocketTask {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "runner.yeelinks.com.cn"
        components.path = "/relay/client"
        components.queryItems = [URLQueryItem(name: "host", value: host.id)]
        guard let url = components.url else { throw CompanionError.badURL }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("runner-client.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        // No Origin header.
        let task = URLSession.shared.webSocketTask(with: request)
        task.resume()
        socket = task
        return task
    }

    private func receiveFrame(_ socket: URLSessionWebSocketTask) async throws -> Data {
        // 30s handshake deadline, matching the host's channel limit.
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                while true {
                    let message = try await socket.receive()
                    switch message {
                    case .data(let data):
                        return data
                    case .string:
                        continue
                    @unknown default:
                        continue
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                throw CompanionError.timeout
            }
            guard let first = try await group.next() else {
                throw CompanionError.timeout
            }
            group.cancelAll()
            return first
        }
    }

    /// Sends companion hello, waits for welcome (first decrypted data
    /// proves pairing), then starts the receive loop and overview.
    private func finishHandshake(socket: URLSessionWebSocketTask,
                                 transport: NoiseTransport) async throws {
        records = Records(transport: transport)
        try sendMessage([
            "type": "hello",
            "versions": [1],
            "client": "ios",
            "build": "Runner15-1.0.5",
        ])
        try await drainOutgoing()

        var welcomed = false
        while !welcomed {
            let frame = try await receiveFrame(socket)
            if let messageData = try records?.receive(frame: frame),
               let message = CompanionMessage.decode(messageData) {
                switch message {
                case .push(.welcome(let name, _, _, let features)):
                    welcomeName = name
                    self.features = features
                    welcomed = true
                case .error(_, let code, let text):
                    throw CompanionError.host(code: code, message: text)
                default:
                    dispatch(message)
                }
            }
            try await flushCredit()
        }

        if let pairing = pairingInFlight {
            PairingStore.save(pairing, for: host)
            pairingInFlight = nil
        }
        reconnectAttempt = 0
        state = .connected
        startReceiveLoop(socket)
        startPingLoop()
        // Initial overview; pushes keep it current afterwards.
        if let data = try? await request(["type": "overview"]),
           let overview = try? JSONDecoder().decode(Overview.self, from: data) {
            self.overview = overview
            lastAttentionCount = overview.attentionCount
        }
    }

    private func startReceiveLoop(_ socket: URLSessionWebSocketTask) {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let frame = try await self?.receiveFrame(socket)
                    guard let self, let frame else { return }
                    if let messageData = try self.records?.receive(frame: frame),
                       let message = CompanionMessage.decode(messageData) {
                        self.dispatch(message)
                    }
                    try await self.flushCredit()
                    try await self.drainOutgoing()
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    for continuation in self.pending.values {
                        continuation.resume(throwing: CompanionError.disconnected)
                    }
                    self.pending = [:]
                    self.teardownSocket()
                    self.records = nil
                    if self.stoppedByUser {
                        if self.state == .connected { self.state = .closed }
                    } else {
                        self.scheduleReconnect()
                    }
                    return
                }
            }
        }
    }

    // MARK: Companion messaging

    enum CompanionError: LocalizedError {
        case badURL
        case timeout
        case disconnected
        case host(code: String, message: String)

        var errorDescription: String? {
            switch self {
            case .badURL: return "地址无效"
            case .timeout: return "连接超时"
            case .disconnected: return "连接已断开"
            case .host(let code, let message): return "[\(code)] \(message)"
            }
        }
    }

    /// Sends a request and awaits its result value (raw JSON).
    /// Times out instead of hanging forever on a half-open
    /// channel (socket dead, no error delivered).
    func request(_ fields: [String: Any],
                 timeout: TimeInterval = 20) async throws -> Data? {
        let id = nextRequestId
        nextRequestId += 1
        var message = fields
        message["id"] = id
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try sendMessage(message)
                Task { try? await drainOutgoing() }
            } catch {
                pending[id] = nil
                continuation.resume(throwing: error)
                return
            }
            Task { [weak self] in
                try? await Task.sleep(
                    nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self,
                      let waiting = self.pending.removeValue(forKey: id)
                else { return }
                waiting.resume(throwing: CompanionError.timeout)
            }
        }
    }

    /// The channel is presumed half-open (ping/attach timed out
    /// while nominally connected): tear it down and reconnect
    /// instead of waiting on a socket that will never error.
    func forceReconnect() {
        guard state == .connected, !stoppedByUser, !hostPaused
        else { return }
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        teardownSocket()
        records = nil
        for continuation in pending.values {
            continuation.resume(throwing: CompanionError.disconnected)
        }
        pending = [:]
        scheduleReconnect()
    }

    private var pingTask: Task<Void, Never>?

    /// Companion ping every 15s; a missed reply means the
    /// channel is half-open, so force a reconnect. This is what
    /// un-sticks a session page sitting on 加载中.
    private func startPingLoop() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, !Task.isCancelled,
                      self.state == .connected else { return }
                do {
                    _ = try await self.request(["type": "ping"],
                                               timeout: 10)
                } catch {
                    self.forceReconnect()
                    return
                }
            }
        }
    }

    /// Fire-and-forget request (input/viewport/detach); result ignored.
    func send(_ fields: [String: Any]) {
        var message = fields
        message["id"] = nextRequestId
        nextRequestId += 1
        try? sendMessage(message)
        Task { try? await drainOutgoing() }
    }

    private func sendMessage(_ fields: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: fields)
        try records?.queue(message: data)
    }

    /// Serialized: concurrent drains (wheel-input flood during
    /// scroll, receive-loop credit flush) interleaved at the
    /// socket.send suspension and overwrote each other's
    /// Records state, corrupting Noise framing and dropping
    /// the channel. One drain at a time; late callers just
    /// flag another pass.
    private var draining = false
    private var drainAgain = false
    private var forceCredit = false

    private func drainOutgoing() async throws {
        if draining {
            drainAgain = true
            return
        }
        draining = true
        defer { draining = false }
        repeat {
            drainAgain = false
            guard let socket else { return }
            if forceCredit, var current = records,
               let frame = try current.flushCreditFrame(force: true) {
                forceCredit = false
                records = current
                try await socket.send(.data(frame))
            }
            while var current = records,
                  let frame = try current.nextFrame() {
                records = current
                try await socket.send(.data(frame))
            }
        } while drainAgain
    }

    /// Grant owed credit back, coalesced: immediately once 64 KiB
    /// is owed, otherwise on a 75ms timer, so heavy terminal
    /// output doesn't turn into one credit frame per output frame.
    /// 64 KiB ≪ the 512 KiB initial credit, so the sender can't
    /// stall waiting for a grant.
    private func flushCredit() async throws {
        guard let current = records else { return }
        if current.pendingCredit >= Records.creditThreshold {
            creditFlushTask?.cancel()
            creditFlushTask = nil
            forceCredit = true
            try await drainOutgoing()
        } else if current.pendingCredit > 0, creditFlushTask == nil {
            creditFlushTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 75_000_000)
                guard let self, !Task.isCancelled else { return }
                self.creditFlushTask = nil
                try? await self.forceFlushCredit()
            }
        }
    }

    private func forceFlushCredit() async throws {
        forceCredit = true
        try await drainOutgoing()
    }

    private func dispatch(_ message: CompanionMessage) {
        switch message {
        case .result(let id, let result):
            pending[id]?.resume(returning: result)
            pending[id] = nil
        case .pong(let id):
            pending[id]?.resume(returning: nil)
            pending[id] = nil
        case .error(let id, let code, let text):
            if let id, let continuation = pending[id] {
                continuation.resume(throwing: CompanionError.host(code: code, message: text))
                pending[id] = nil
            }
        case .push(let push):
            switch push {
            case .overview(let overview):
                self.overview = overview
                checkAttentionHaptic()
            case .status(let session, let status, let reason, let unread):
                if var overview, var info = overview.sessions[session] {
                    info.status = status
                    info.reason = reason
                    info.unread = unread
                    overview.sessions[session] = info
                    self.overview = overview
                    checkAttentionHaptic()
                }
            case .snapshot(let session, let seq, let cols, let rows,
                           let data, let more, let preceding, let unfinished):
                terminalSinks[session]?.onSnapshot(
                    seq, cols, rows, data, more, preceding, unfinished)
            case .output(let session, let seq, let data):
                terminalSinks[session]?.onOutput(seq, data)
            case .resized(let session, let seq, let cols, let rows, let kind, let name):
                terminalSinks[session]?.onResized(seq, cols, rows, kind, name)
            case .closed(let session, let reason):
                terminalSinks[session]?.onClosed(reason)
            case .closing(let reason):
                if reason == "paused" {
                    hostPaused = true
                    reconnectTask?.cancel()
                    reconnectTask = nil
                    state = .paused
                }
            case .welcome, .unknown:
                break
            }
        }
    }

    /// Vibrate once when the attention count grows (a session
    /// newly needs the person or a mission ask arrives), at most
    /// every 5s, foreground only.
    private func checkAttentionHaptic() {
        let count = attentionCount
        defer { lastAttentionCount = count }
        guard hapticsEnabled, count > lastAttentionCount,
              UIApplication.shared.applicationState == .active,
              Date().timeIntervalSince(lastHapticAt) > 5 else { return }
        lastHapticAt = Date()
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    func registerTerminal(session: String, sink: TerminalSink) {
        terminalSinks[session] = sink
    }

    func unregisterTerminal(session: String) {
        terminalSinks[session] = nil
    }

    private static func randomBytes(_ count: Int) -> Data {
        var bytes = Data(count: count)
        _ = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!)
        }
        return bytes
    }
}
