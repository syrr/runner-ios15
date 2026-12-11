import Foundation

/// After approval the enrollment must complete a first /relay/host
/// connection (hello -> welcome) before claimExpiresAt, otherwise the
/// service reclaims it. We connect once to activate, then disconnect;
/// the device simply shows offline afterwards.
enum ActivationService {
    static func activate(credential: String) async throws {
        guard let url = URL(string: "wss://runner.yeelinks.com.cn/relay/host") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        request.setValue("runner-relay.v1", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        // No Origin header: the service refuses upgrades that carry one.

        let task = URLSession.shared.webSocketTask(with: request)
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
        let helloData = try JSONSerialization.data(withJSONObject: hello)
        try await task.send(.string(String(decoding: helloData, as: UTF8.self)))

        // Wait for welcome, ignoring anything else, with a deadline.
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let message = try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
                group.addTask { try await task.receive() }
                group.addTask {
                    try await Task.sleep(nanoseconds: 20_000_000_000)
                    throw APIError.invalidResponse
                }
                guard let first = try await group.next() else { throw APIError.invalidResponse }
                group.cancelAll()
                return first
            }
            if case .string(let text) = message,
               let data = text.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["type"] as? String == "welcome" {
                return
            }
        }
        throw APIError.invalidResponse
    }
}
