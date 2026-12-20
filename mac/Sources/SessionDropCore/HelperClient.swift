import Foundation

/// Where the helper lives on the machine and the environment it runs with.
public struct HelperLocation: Sendable, Equatable {
    public static let defaultPath = "~/.local/bin/sessiondrop"

    /// Remote path; may start with `~/`.
    public var path: String
    /// `K=V` pairs put in front of every helper call with `env` (tests: `SESSIONDROP_HOME=…`).
    public var environment: [String]

    public init(path: String = HelperLocation.defaultPath, environment: [String] = []) {
        self.path = path
        self.environment = environment
    }

    /// The quoted command line for `sessiondrop <args…>`.
    public func commandLine(_ args: [String]) -> String {
        var parts: [String] = []
        if !environment.isEmpty {
            parts.append("env")
            parts += environment.map(ShellQuote.quote)
        }
        parts.append(ShellQuote.path(path))
        parts += args.map(ShellQuote.quote)
        return parts.joined(separator: " ")
    }
}

public enum DeliverMode: String, Sendable, Codable { case auto, tmux, socket, none }
public enum DeliverAction: String, Sendable, Codable { case paste, send }

/// The JSON object `sessiondrop deliver --input-json` reads from stdin.
struct DeliverInput: Codable, Equatable {
    var text: String?
    var note: String?
    var template: String?
}

/// Typed calls of the helper's commands over a transport.
public struct HelperClient: Sendable {
    public let transport: any Transport
    public let location: HelperLocation

    public init(transport: any Transport, location: HelperLocation = HelperLocation()) {
        self.transport = transport
        self.location = location
    }

    // MARK: - commands

    public func version() async throws -> HelperVersion {
        try decode(HelperVersion.self, try await call(["version"]))
    }

    public func sessions() async throws -> [Session] {
        try decode(SessionsEnvelope.self, try await call(["sessions"])).sessions ?? []
    }

    /// `sessiondrop recv`: uploads a local file; size and sha256 are computed here.
    public func recv(file: URL, session: String, name: String? = nil) async throws -> RecvResult {
        let (sha, size) = try SHA256.hex(fileAt: file)
        let r = try await call(["recv", "--session", session, "--name", name ?? file.lastPathComponent,
                                "--size", String(size), "--sha256", sha], input: .file(file))
        let res = try decode(RecvResult.self, r)
        guard res.sha256.lowercased() == sha else {
            throw SessionDropError.checksumMismatch(expected: sha, actual: res.sha256)
        }
        return res
    }

    /// `sessiondrop deliver`. Exit 4 (level unavailable) throws `.helper` with the partial result.
    public func deliver(session: String, mode: DeliverMode = .auto, action: DeliverAction = .paste,
                        paths: [String] = [], text: String? = nil, note: String? = nil,
                        template: String? = nil) async throws -> DeliverResult {
        var args = ["deliver", "--session", session, "--mode", mode.rawValue, "--action", action.rawValue]
        for p in paths { args += ["--path", p] }
        // text, note and template go on stdin as one JSON object: an ssh command line is visible in `ps`
        // on the machine (and in its logs), stdin is not
        var body = DeliverInput()
        if let text, !text.isEmpty { body.text = text }
        if let note, !note.isEmpty { body.note = note }
        // the message template applies to level S only; the helper ignores it for a paste
        if let template, !template.isEmpty { body.template = template }
        var input: ProcessInput = .none
        if body.text != nil || body.note != nil || body.template != nil {
            args.append("--input-json")
            input = .data(try JSONEncoder().encode(body))
        }
        return try decode(DeliverResult.self, try await call(args, input: input))
    }

    /// `sessiondrop fetch <id>` into a local file (raw bytes on stdout; errors on stderr).
    /// With `maxSize` the transfer is cut as soon as more bytes than that are in the file, and a
    /// file of any other size is rejected (see `SizeLimitedFetch`).
    public func fetch(id: String, to url: URL, maxSize: Int64? = nil) async throws {
        let line = location.commandLine(["fetch", id])
        let r: ProcessResult
        if let maxSize {
            r = try await SizeLimitedFetch.run(transport, line, to: url, maxSize: maxSize)
        } else {
            r = try await transport.run(line, input: .none, output: .file(url))
        }
        if r.status != 0 {
            try? FileManager.default.removeItem(at: url)
            if r.status == 126 || r.status == 127 { throw SessionDropError.helperMissing(r.stderr) }
            throw SessionDropError.helper(code: Int(r.status), message: r.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                                    exitStatus: r.status, deliver: nil)
        }
    }

    public func ack(id: String) async throws {
        _ = try await call(["ack", id])
    }

    /// `sessiondrop watch` as a stream of decoded events. Undecodable lines are skipped.
    public func watch() throws -> (events: AsyncThrowingStream<Event, Error>, cancel: @Sendable () -> Void) {
        let ls = try transport.stream(location.commandLine(["watch"]))
        let (stream, cont) = AsyncThrowingStream<Event, Error>.makeStream()
        let task = Task {
            do {
                for try await line in ls.lines {
                    guard let data = line.data(using: .utf8),
                          let e = try? JSONDecoder().decode(Event.self, from: data) else { continue }
                    cont.yield(e)
                }
                cont.finish()
            } catch {
                cont.finish(throwing: error)
            }
        }
        cont.onTermination = { _ in
            ls.cancel()
            task.cancel()
        }
        return (stream, ls.cancel)
    }

    // MARK: - plumbing

    /// Runs `sessiondrop <args>` and returns stdout of a successful call. Helper errors are mapped from
    /// the `{"error":…}` object; exit 126/127 from the remote shell means the helper is missing.
    public func call(_ args: [String], input: ProcessInput = .none) async throws -> Data {
        let r = try await transport.run(location.commandLine(args), input: input, output: .capture)
        if r.status == 0 { return r.stdout }
        if let env = try? JSONDecoder().decode(ErrorEnvelope.self, from: firstLine(r.stdout)) {
            let partial = try? JSONDecoder().decode(DeliverResult.self, from: firstLine(r.stdout))
            throw SessionDropError.helper(code: env.error.code, message: env.error.message, exitStatus: r.status,
                                    deliver: partial)
        }
        if r.status == 126 || r.status == 127 {
            throw SessionDropError.helperMissing(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        throw SessionDropError.helper(code: Int(r.status), message: r.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                                exitStatus: r.status, deliver: nil)
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: firstLine(data))
        } catch {
            let shown = String(decoding: data.prefix(200), as: UTF8.self)
            throw SessionDropError.protocolViolation("cannot decode \(T.self) from \(shown.debugDescription)")
        }
    }

    private func firstLine(_ d: Data) -> Data {
        if let nl = d.firstIndex(of: 0x0a) { return Data(d[d.startIndex..<nl]) }
        return d
    }
}
