import Foundation
import UIKit

/// Talks to the Runner remote-access service (Connect JSON API).
/// Protocol: docs/features/archive/836-web-remote-control.md in yicheng47/runner.
struct RunnerAPI {
    static let origin = "https://runner.yeelinks.com.cn"

    static var hostInfo: HostInfo {
        let device = UIDevice.current
        var hostname = device.name
        if hostname.isEmpty { hostname = "iPhone" }
        // Service rule: hostname 1-255 bytes.
        while hostname.utf8.count > 255 { hostname.removeLast() }
        return HostInfo(
            hostname: hostname,
            platform: "linux", // service only accepts macos/windows/linux
            arch: "arm64",
            osVersion: "iOS \(device.systemVersion)",
            runnerVersion: "0.2.2"
        )
    }

    private struct ErrorBody: Decodable {
        var code: String?
        var message: String?
    }

    private func post<T: Decodable>(_ service: String, _ method: String,
                                    body: [String: Any],
                                    credential: String? = nil) async throws -> T {
        guard let url = URL(string: "\(Self.origin)/api/runner_server.v1.\(service)/\(method)") else {
            throw APIError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let credential {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 30

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw APIError.network(error)
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        if http.statusCode != 200 {
            let err = try? JSONDecoder().decode(ErrorBody.self, from: data)
            throw APIError.http(status: http.statusCode, code: err?.code, message: err?.message)
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.invalidResponse
        }
    }

    func startEnrollment(identity: IdentityKey) async throws -> StartEnrollmentResponse {
        let info = Self.hostInfo
        let body: [String: Any] = [
            "host": [
                "hostname": info.hostname,
                "platform": info.platform,
                "arch": info.arch,
                "osVersion": info.osVersion,
                "runnerVersion": info.runnerVersion,
            ],
            "hostKey": identity.publicKeyData.base64EncodedString(),
        ]
        return try await post("HostEnrollmentService", "StartEnrollment", body: body)
    }

    func pollEnrollment(deviceCode: String) async throws -> PollEnrollmentResponse {
        try await post("HostEnrollmentService", "PollEnrollment",
                       body: ["deviceCode": deviceCode])
    }

    func listAccountHosts(credential: String) async throws -> [ComputerHost] {
        let response: ListAccountHostsResponse = try await post(
            "HostClientService", "ListAccountHosts", body: [:], credential: credential)
        return response.hosts ?? []
    }

    func signOut(credential: String) async throws {
        struct Empty: Decodable {}
        let _: Empty = try await post("HostEnrollmentService", "SignOutHost",
                                      body: [:], credential: credential)
    }
}
