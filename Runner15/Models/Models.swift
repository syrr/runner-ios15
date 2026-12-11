import Foundation

/// Host info sent at enrollment and in the relay `hello`.
/// The service only accepts platform macos/windows/linux, so this iOS
/// client reports "linux"; hostname/osVersion/runnerVersion are honest.
struct HostInfo: Codable, Equatable {
    var hostname: String
    var platform: String
    var arch: String
    var osVersion: String
    var runnerVersion: String
}

struct Account: Codable, Equatable {
    var username: String
    var displayName: String
}

struct StartEnrollmentResponse: Decodable {
    var deviceCode: String
    var userCode: String
    var verificationUri: String?
    var verificationUriComplete: String?
    var expiresIn: Int?
    var interval: Int?
}

struct PollEnrollmentResponse: Decodable {
    var state: String
    var hostId: String?
    var credential: String?
    var relayUrl: String?
    var account: Account?
    var claimExpiresAt: String?
}

struct ComputerHost: Decodable, Identifiable, Equatable {
    var id: String
    var name: String
    var info: HostInfo?
    var fingerprint: String?
    var online: Bool?
    var connectedAt: String?
    var lastSeenAt: String?
    var isSelf: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, info, fingerprint, online, connectedAt, lastSeenAt
        case isSelf = "self"
    }

    var isOnline: Bool { online ?? false }
    var isSelfHost: Bool { isSelf ?? false }
}

struct ListAccountHostsResponse: Decodable {
    var hosts: [ComputerHost]?
}

/// What we persist after a successful enrollment.
struct Enrollment: Codable, Equatable {
    var hostId: String
    var credential: String
    var account: Account
}

enum APIError: LocalizedError {
    case http(status: Int, code: String?, message: String?)
    case invalidResponse
    case network(Error)

    var isUnauthenticated: Bool {
        if case .http(_, let code, _) = self { return code == "unauthenticated" }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .http(let status, let code, let message):
            if let message, !message.isEmpty { return message }
            if let code { return "\(code)（HTTP \(status)）" }
            return "请求失败（HTTP \(status)）"
        case .invalidResponse:
            return "服务返回了无法识别的响应"
        case .network(let error):
            return "网络错误：\(error.localizedDescription)"
        }
    }
}
