import Foundation

/// Keeps the /relay/host connection open while the app is in the
/// foreground and enrolled, so the hub shows this device online
/// (presence is exactly this host connection). We never serve as a
/// host: inbound channelOpen requests are refused with closeChannel.
///
/// The same connection performs the first hello -> welcome that
/// activates a fresh enrollment before its claim deadline.
@MainActor
final class HostPresenceService: ObservableObject {
    @Published private(set) var connected = false

    private var credential: String?
    private var socket: URLSessionWebSocketTask?
    private var loopTask: Task<Void, Never>?
    private var generation = 0
    private var attempt = 0
    /// Set when the service told us to stop for good (4001 credential
    /// in use elsewhere, 4003 removed/deactivated); resume() then
    /// stays off until start() is called with a credential again.
    private var halted = false
    private var welcomeWaiters: [CheckedContinuation<Void, Error>] = []

    /// Starts (or keeps) the presence loop for this credential.
    func start(credential: String) {
        if self.credential == credential, loopTask != nil { return }
        stopLoop()
        self.credential = credential
        halted = false
        attempt = 0
        launchLoop()
    }

    /// Enrollment activation: connect and wait for the first welcome.
    /// The connection then stays open as the presence connection.
    func activate(credential: String) async throws {
        start(credential: credential)
        if connected { return }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        if self.connected {
                            continuation.resume()
                        } else {
                            self.welcomeWaiters.append(continuation)
                        }
                    }
                }
                group.addTask { @MainActor in
                    try await Task.sleep(nanoseconds: 20_000_000_000)
                    // Resume the waiter too, or the group would wait
                    // on its continuation forever.
                    self.failWaiters(APIError.invalidResponse)
                    throw APIError.invalidResponse
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            // Activation failed; don't keep a presence connection for
            // an enrollment that was never saved.
            stop()
            throw error
        }
    }

    /// App went to background: drop the connection (device shows
    /// offline), keep the credential for resume().
    func pause() {
        stopLoop()
        connected = false
    }

    /// App returned to foreground.
    func resume() {
        guard credential != nil, !halted, loopTask == nil else { return }
        attempt = 0
        launchLoop()
    }

    /// Sign-out / enrollment cleared: disconnect and forget.
    func stop() {
        stopLoop()
        credential = nil
        halted = false
        connected = false
        failWaiters(APIError.invalidResponse)
    }

    // MARK: - Loop

    private func launchLoop() {
        generation += 1
        let generation = self.generation
        loopTask = Task { [weak self] in
            await self?.runLoop(generation: generation)
        }
    }

    private func stopLoop() {
        generation += 1
        loopTask?.cancel()
        loopTask = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    private func runLoop(generation: Int) async {
        while !Task.isCancelled, generation == self.generation,
              let credential {
            let closeCode = await connectOnce(credential: credential,
                                              generation: generation)
            connected = false
            socket = nil
            if Task.isCancelled || generation != self.generation { return }
            if closeCode == 4001 || closeCode == 4003 {
                // Credential in use elsewhere, or host removed /
                // account deactivated: reconnecting won't help.
                halted = true
                loopTask = nil
                failWaiters(APIError.invalidResponse)
                return
            }
            // Exponential backoff with full jitter, capped at 60s.
            let cap = min(60.0, pow(2.0, Double(attempt)))
            attempt += 1
            let delay = Double.random(in: 0...cap)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    /// One connection: hello, then receive until it drops.
    /// Returns the WebSocket close code, if any.
    private func connectOnce(credential: String, generation: Int) async -> Int? {
        guard let url = URL(string: "wss://runner.yeelinks.com.cn/relay/host") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("runner-relay.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        // No Origin header: the service refuses upgrades that carry one.

        let task = URLSession.shared.webSocketTask(with: request)
        socket = task
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let info = RunnerAPI.hostInfo
        let hello: [String: Any] = [
            "type": "hello",
            "host": [
                "hostname": info.hostname,
                "platform": info.platform,
                "arch": info.arch,
                "osVersion": info.osVersion,
                "runnerVersion": info.runnerVersion,
            ],
            "features": ["channels"],
        ]
        guard let helloData = try? JSONSerialization.data(withJSONObject: hello) else {
            return nil
        }
        do {
            try await task.send(.string(String(decoding: helloData, as: UTF8.self)))
            // Receive loop; the service pings every 25s and
            // URLSession answers pongs automatically.
            while !Task.isCancelled, generation == self.generation {
                let message = try await task.receive()
                guard case .string(let text) = message,
                      let data = text.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = object["type"] as? String else {
                    continue // binary frames and anything unparsable
                }
                switch type {
                case "welcome":
                    connected = true
                    attempt = 0
                    let waiters = welcomeWaiters
                    welcomeWaiters = []
                    waiters.forEach { $0.resume() }
                case "channelOpen":
                    // iOS never serves as a host; refuse the channel.
                    if let channel = object["channel"] as? NSNumber {
                        let close: [String: Any] = [
                            "type": "closeChannel",
                            "channel": channel.intValue,
                        ]
                        if let closeData = try? JSONSerialization.data(withJSONObject: close) {
                            try? await task.send(.string(String(decoding: closeData, as: UTF8.self)))
                        }
                    }
                default:
                    continue
                }
            }
        } catch {
            // Fall through to close-code handling below.
        }
        return task.closeCode.rawValue
    }

    private func failWaiters(_ error: Error) {
        let waiters = welcomeWaiters
        welcomeWaiters = []
        waiters.forEach { $0.resume(throwing: error) }
    }
}
