import Foundation

// Codable mirrors of the helper's wire protocol (helper/internal/proto/proto.go, spec §4).
// Unknown fields are ignored; missing optional fields get the helper's zero values.

public struct TmuxTarget: Codable, Sendable, Equatable {
    public var session: String
    public var window: String
    public var pane: String

    public init(session: String, window: String, pane: String) {
        self.session = session
        self.window = window
        self.pane = pane
    }
}

public struct Session: Codable, Sendable, Equatable, Identifiable {
    public var key: String
    public var kind: String
    public var name: String
    public var cwd: String
    public var project: String
    public var pid: Int
    public var startedAt: String
    public var mode: String
    public var remote: Bool
    public var state: String
    public var waitingFor: String?
    public var ccVersion: String
    public var tmux: TmuxTarget?
    public var socket: Bool
    public var deliver: [String]
    public var inbound: String

    public var id: String { key }

    public init(key: String, kind: String = "claude-code", name: String, cwd: String = "", project: String = "",
                pid: Int = 0, startedAt: String = "", mode: String = "interactive", remote: Bool = false,
                state: String = "unknown", waitingFor: String? = nil, ccVersion: String = "", tmux: TmuxTarget? = nil,
                socket: Bool = false, deliver: [String] = [], inbound: String = "unknown") {
        self.key = key
        self.kind = kind
        self.name = name
        self.cwd = cwd
        self.project = project
        self.pid = pid
        self.startedAt = startedAt
        self.mode = mode
        self.remote = remote
        self.state = state
        self.waitingFor = waitingFor
        self.ccVersion = ccVersion
        self.tmux = tmux
        self.socket = socket
        self.deliver = deliver
        self.inbound = inbound
    }

    enum CodingKeys: String, CodingKey {
        case key, kind, name, cwd, project, pid, startedAt, mode, remote, state, waitingFor, ccVersion, tmux, socket,
             deliver, inbound
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        project = try c.decodeIfPresent(String.self, forKey: .project) ?? ""
        pid = try c.decodeIfPresent(Int.self, forKey: .pid) ?? 0
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt) ?? ""
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        remote = try c.decodeIfPresent(Bool.self, forKey: .remote) ?? false
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "unknown"
        waitingFor = try c.decodeIfPresent(String.self, forKey: .waitingFor)
        ccVersion = try c.decodeIfPresent(String.self, forKey: .ccVersion) ?? ""
        tmux = try c.decodeIfPresent(TmuxTarget.self, forKey: .tmux)
        socket = try c.decodeIfPresent(Bool.self, forKey: .socket) ?? false
        deliver = try c.decodeIfPresent([String].self, forKey: .deliver) ?? []
        inbound = try c.decodeIfPresent(String.self, forKey: .inbound) ?? "unknown"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key, forKey: .key)
        try c.encode(kind, forKey: .kind)
        try c.encode(name, forKey: .name)
        try c.encode(cwd, forKey: .cwd)
        try c.encode(project, forKey: .project)
        try c.encode(pid, forKey: .pid)
        try c.encode(startedAt, forKey: .startedAt)
        try c.encode(mode, forKey: .mode)
        if remote { try c.encode(remote, forKey: .remote) }
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(waitingFor, forKey: .waitingFor)
        try c.encode(ccVersion, forKey: .ccVersion)
        try c.encode(tmux, forKey: .tmux)
        try c.encode(socket, forKey: .socket)
        try c.encode(deliver, forKey: .deliver)
        try c.encode(inbound, forKey: .inbound)
    }
}

/// Output of `sessiondrop deliver` (also carried by its exit-4 error object).
public struct DeliverResult: Codable, Sendable, Equatable {
    public var level: String
    public var held: String?
    public var reason: String?
    public var written: [String]?

    public init(level: String, held: String? = nil, reason: String? = nil, written: [String]? = nil) {
        self.level = level
        self.held = held
        self.reason = reason
        self.written = written
    }
}

/// Output of `sessiondrop recv`.
public struct RecvResult: Codable, Sendable, Equatable {
    public var path: String
    public var size: Int64
    public var sha256: String
    public var fallback: Bool
    public var reason: String?

    public init(path: String, size: Int64, sha256: String, fallback: Bool = false, reason: String? = nil) {
        self.path = path
        self.size = size
        self.sha256 = sha256
        self.fallback = fallback
        self.reason = reason
    }

    enum CodingKeys: String, CodingKey { case path, size, sha256, fallback, reason }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        fallback = try c.decodeIfPresent(Bool.self, forKey: .fallback) ?? false
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }
}

/// One file an agent sent with `sessiondrop send`.
public struct OutboxItem: Codable, Sendable, Equatable {
    public var id: String
    public var session: String
    public var sessionName: String
    public var machine: String
    public var name: String
    public var size: Int64
    public var sha256: String
    public var note: String?
    public var createdAt: String
    public var acked: Bool

    public init(id: String, session: String = "", sessionName: String = "", machine: String = "", name: String,
                size: Int64, sha256: String, note: String? = nil, createdAt: String = "", acked: Bool = false) {
        self.id = id
        self.session = session
        self.sessionName = sessionName
        self.machine = machine
        self.name = name
        self.size = size
        self.sha256 = sha256
        self.note = note
        self.createdAt = createdAt
        self.acked = acked
    }

    enum CodingKeys: String, CodingKey {
        case id, session, sessionName, machine, name, size, sha256, note, createdAt, acked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        sessionName = try c.decodeIfPresent(String.self, forKey: .sessionName) ?? ""
        machine = try c.decodeIfPresent(String.self, forKey: .machine) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        acked = try c.decodeIfPresent(Bool.self, forKey: .acked) ?? false
    }
}

/// One JSONL line of `sessiondrop watch`. A missing `sessions` field decodes as an empty list.
public struct Event: Codable, Sendable, Equatable {
    public var v: Int
    public var type: String
    public var helper: String?
    public var machine: String?
    public var sessions: [Session]
    public var items: [OutboxItem]
    public var time: String

    public init(v: Int = 1, type: String, helper: String? = nil, machine: String? = nil, sessions: [Session] = [],
                items: [OutboxItem] = [], time: String = "") {
        self.v = v
        self.type = type
        self.helper = helper
        self.machine = machine
        self.sessions = sessions
        self.items = items
        self.time = time
    }

    enum CodingKeys: String, CodingKey { case v, type, helper, machine, sessions, items, time }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 0
        type = try c.decode(String.self, forKey: .type)
        helper = try c.decodeIfPresent(String.self, forKey: .helper)
        machine = try c.decodeIfPresent(String.self, forKey: .machine)
        sessions = try c.decodeIfPresent([Session].self, forKey: .sessions) ?? []
        items = try c.decodeIfPresent([OutboxItem].self, forKey: .items) ?? []
        time = try c.decodeIfPresent(String.self, forKey: .time) ?? ""
    }
}

/// Output of `sessiondrop version`.
public struct HelperVersion: Codable, Sendable, Equatable {
    public var helper: String
    public var `protocol`: Int
    public var adapter: String?
}

/// Output of `sessiondrop send` (the agent's side; used by tests and scripts).
public struct SendResult: Codable, Sendable, Equatable {
    public var status: String
    public var items: [String]
}

/// `{"error":{"code":…,"message":…}}` from the helper.
public struct ErrorBody: Codable, Sendable, Equatable {
    public var code: Int
    public var message: String
}

struct ErrorEnvelope: Decodable {
    var error: ErrorBody
}

struct SessionsEnvelope: Decodable {
    var sessions: [Session]?
}

/// Protocol version this client speaks (proto.ProtocolVersion).
public let sessiondropProtocolVersion = 1
