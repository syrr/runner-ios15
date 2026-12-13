import Foundation

/// Companion protocol v1 models (spec Phase 2). Decoding tolerates
/// unknown fields and unknown enum values, per the versioning rules.
public struct Overview: Decodable, Equatable {
    public var projects: [Project]
    public var tabs: [Tab]
    public var missions: [Mission]
    public var sessions: [String: SessionInfo]
    public var sidebar: [SidebarNode]?

    public struct Project: Decodable, Equatable, Identifiable {
        public var id: String
        public var name: String
    }

    public struct Tab: Decodable, Equatable, Identifiable {
        public var id: String
        public var project: String?
        public var name: String?
        public var pinned: Bool
        public var panes: Pane?
        public var shells: [String]

        enum CodingKeys: String, CodingKey {
            case id, project, name, pinned, panes, shells
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            project = try c.decodeIfPresent(String.self, forKey: .project)
            name = try c.decodeIfPresent(String.self, forKey: .name)
            pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
            panes = try c.decodeIfPresent(Pane.self, forKey: .panes)
            shells = try c.decodeIfPresent([String].self, forKey: .shells) ?? []
        }

        /// Session ids in pane layout order.
        public var paneSessions: [String] { panes?.sessions ?? [] }
    }

    public indirect enum Pane: Decodable, Equatable {
        case leaf(session: String?)
        case split(direction: String, sizes: [Double], a: Pane, b: Pane)
        case unknown

        enum CodingKeys: String, CodingKey {
            case session, split, sizes, a, b
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if c.contains(.split) {
                let direction = try c.decodeIfPresent(String.self, forKey: .split) ?? "row"
                let sizes = try c.decodeIfPresent([Double].self, forKey: .sizes) ?? []
                if let a = try c.decodeIfPresent(Pane.self, forKey: .a),
                   let b = try c.decodeIfPresent(Pane.self, forKey: .b) {
                    self = .split(direction: direction, sizes: sizes, a: a, b: b)
                } else {
                    self = .unknown
                }
            } else if c.contains(.session) {
                self = .leaf(session: try c.decodeIfPresent(String.self, forKey: .session))
            } else {
                self = .unknown
            }
        }

        public var sessions: [String] {
            switch self {
            case .leaf(let session):
                return session.map { [$0] } ?? []
            case .split(_, _, let a, let b):
                return a.sessions + b.sessions
            case .unknown:
                return []
            }
        }
    }

    public struct Mission: Decodable, Equatable, Identifiable {
        public var id: String
        public var project: String?
        public var title: String
        public var crew: String?
        public var state: String
        public var pinned: Bool
        public var members: [Member]
        public var asks: [Ask]
        public var shells: [String]

        public struct Member: Decodable, Equatable {
            public var handle: String
            public var session: String
            public var lead: Bool
        }

        public struct Ask: Decodable, Equatable, Identifiable {
            public var question: String
            public var from: String
            public var prompt: String
            public var choices: [String]?
            public var id: String { question }
        }

        enum CodingKeys: String, CodingKey {
            case id, project, title, crew, state, pinned, members, asks, shells
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            project = try c.decodeIfPresent(String.self, forKey: .project)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
            crew = try c.decodeIfPresent(String.self, forKey: .crew)
            state = try c.decodeIfPresent(String.self, forKey: .state) ?? "stopped"
            pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
            members = try c.decodeIfPresent([Member].self, forKey: .members) ?? []
            asks = try c.decodeIfPresent([Ask].self, forKey: .asks) ?? []
            shells = try c.decodeIfPresent([String].self, forKey: .shells) ?? []
        }
    }

    public struct SessionInfo: Decodable, Equatable {
        public var kind: String
        public var title: String?
        public var runtime: String?
        public var cwd: String?
        public var status: String
        public var reason: String?
        public var unread: Bool

        enum CodingKeys: String, CodingKey {
            case kind, title, runtime, cwd, status, reason, unread
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "chat"
            title = try c.decodeIfPresent(String.self, forKey: .title)
            runtime = try c.decodeIfPresent(String.self, forKey: .runtime)
            cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
            status = try c.decodeIfPresent(String.self, forKey: .status) ?? "idle"
            reason = try c.decodeIfPresent(String.self, forKey: .reason)
            unread = try c.decodeIfPresent(Bool.self, forKey: .unread) ?? false
        }
    }

    public struct SidebarNode: Decodable, Equatable {
        public var kind: String
        public var id: String
        public var parent: String?
        public var position: Int
        public var pinnedPosition: Int?
    }

    enum CodingKeys: String, CodingKey {
        case projects, tabs, missions, sessions, sidebar
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projects = try c.decodeIfPresent([Project].self, forKey: .projects) ?? []
        tabs = try c.decodeIfPresent([Tab].self, forKey: .tabs) ?? []
        missions = try c.decodeIfPresent([Mission].self, forKey: .missions) ?? []
        sessions = try c.decodeIfPresent([String: SessionInfo].self, forKey: .sessions) ?? [:]
        sidebar = try c.decodeIfPresent([SidebarNode].self, forKey: .sidebar)
    }
}

/// Host pushes the client acts on.
public enum CompanionPush {
    case welcome(name: String, runnerVersion: String, platform: String, features: [String])
    case overview(Overview)
    case status(session: String, status: String, reason: String?, unread: Bool)
    case snapshot(session: String, seq: Int, cols: Int, rows: Int,
                  data: Data, more: Bool, precedingChar: String?, unfinishedLen: Int)
    case output(session: String, seq: Int, data: Data)
    case resized(session: String, seq: Int, cols: Int, rows: Int, controllerKind: String, controllerName: String?)
    case closed(session: String, reason: String)
    /// Host is closing the channel (reason "paused" = remote
    /// access paused on the host, "unknown" otherwise).
    case closing(reason: String)
    case unknown(type: String)
}

public enum CompanionMessage {
    case result(id: Int, result: Data?) // raw JSON of the result value
    case error(id: Int?, code: String, message: String)
    /// Ping reply is its own message type, not a result.
    case pong(id: Int)
    case push(CompanionPush)

    public static func decode(_ data: Data) -> CompanionMessage? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let type = dict["type"] as? String else {
            return nil
        }
        switch type {
        case "result":
            guard let id = dict["id"] as? Int else { return nil }
            var raw: Data?
            if let result = dict["result"], !(result is NSNull) {
                raw = try? JSONSerialization.data(withJSONObject: result)
            }
            return .result(id: id, result: raw)
        case "pong":
            return .pong(id: dict["id"] as? Int ?? -1)
        case "error":
            return .error(
                id: dict["id"] as? Int,
                code: dict["code"] as? String ?? "failed",
                message: dict["message"] as? String ?? "")
        case "welcome":
            return .push(.welcome(
                name: dict["name"] as? String ?? "",
                runnerVersion: dict["runnerVersion"] as? String ?? "",
                platform: dict["platform"] as? String ?? "",
                features: dict["features"] as? [String] ?? []))
        case "overview":
            guard let overview = try? JSONDecoder().decode(Overview.self, from: data)
            else { return .push(.unknown(type: type)) }
            return .push(.overview(overview))
        case "status":
            return .push(.status(
                session: dict["session"] as? String ?? "",
                status: dict["status"] as? String ?? "idle",
                reason: dict["reason"] as? String,
                unread: dict["unread"] as? Bool ?? false))
        case "snapshot":
            return .push(.snapshot(
                session: dict["session"] as? String ?? "",
                seq: dict["seq"] as? Int ?? 0,
                cols: dict["cols"] as? Int ?? 0,
                rows: dict["rows"] as? Int ?? 0,
                data: (dict["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data(),
                more: dict["more"] as? Bool ?? false,
                precedingChar: dict["precedingChar"] as? String,
                unfinishedLen: dict["unfinishedLen"] as? Int ?? 0))
        case "output":
            return .push(.output(
                session: dict["session"] as? String ?? "",
                seq: dict["seq"] as? Int ?? 0,
                data: (dict["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()))
        case "resized":
            let controller = dict["controller"] as? [String: Any]
            return .push(.resized(
                session: dict["session"] as? String ?? "",
                seq: dict["seq"] as? Int ?? 0,
                cols: dict["cols"] as? Int ?? 0,
                rows: dict["rows"] as? Int ?? 0,
                controllerKind: controller?["kind"] as? String ?? "none",
                controllerName: controller?["name"] as? String))
        case "closed":
            return .push(.closed(
                session: dict["session"] as? String ?? "",
                reason: dict["reason"] as? String ?? "unknown"))
        case "closing":
            return .push(.closing(
                reason: dict["reason"] as? String ?? "unknown"))
        default:
            return .push(.unknown(type: type))
        }
    }
}
