import Foundation

// `--replay <jsonl>`: a Transport that plays a recorded helper stream (mac/Fixtures/record/).
//
// File format, one JSON object per line:
//   {"t":"meta","recordedAt":…,"helper":…,"note":…}
//   {"t":"watch","atMs":<ms since the start of the recording>,"event":{…one `sessiondrop watch` line…}}
//   {"t":"call","label":…,"cmd":"sessions|recv|deliver|fetch|ack|version|…","args":[…],
//    "status":<exit code>,"stdout":"…","stdoutB64":"…(fetch)","stderr":"…"}
// Every line was captured from the real helper; nothing is written by hand.

public struct ReplayCall: Sendable, Equatable {
    public var label: String
    public var cmd: String
    public var args: [String]
    public var status: Int32
    public var stdout: Data
    public var stderr: String
    /// What the recorded command read on stdin (`recv`): the file that was uploaded.
    public var input: Data?

    /// Value of `--name` in the recorded arguments, nil if absent.
    func option(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

public struct ReplayWatchLine: Sendable, Equatable {
    public var atMs: Int
    public var event: Event
    public var raw: String
}

public struct ReplayFixture: Sendable {
    public var note: String
    public var helperVersion: String
    public var calls: [ReplayCall]
    public var watch: [ReplayWatchLine]

    public init(calls: [ReplayCall], watch: [ReplayWatchLine], note: String = "", helperVersion: String = "") {
        self.calls = calls
        self.watch = watch
        self.note = note
        self.helperVersion = helperVersion
    }

    public init(contentsOf url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        var calls: [ReplayCall] = []
        var watch: [ReplayWatchLine] = []
        var note = "", helper = ""
        for (n, line) in text.split(whereSeparator: \.isNewline).enumerated() {
            guard let d = line.data(using: .utf8),
                  let obj = try JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let t = obj["t"] as? String else {
                throw SessionDropError.local("replay: line \(n + 1) is not a record")
            }
            switch t {
            case "meta":
                note = obj["note"] as? String ?? ""
                helper = obj["helper"] as? String ?? ""
            case "watch":
                guard let ev = obj["event"], let evData = try? JSONSerialization.data(withJSONObject: ev),
                      let event = try? JSONDecoder().decode(Event.self, from: evData) else {
                    throw SessionDropError.local("replay: line \(n + 1): bad watch event")
                }
                let raw = String(decoding: evData, as: UTF8.self)
                watch.append(ReplayWatchLine(atMs: obj["atMs"] as? Int ?? 0, event: event, raw: raw))
            case "call":
                var out = Data((obj["stdout"] as? String ?? "").utf8)
                if let b64 = obj["stdoutB64"] as? String, let b = Data(base64Encoded: b64) { out = b }
                else if !out.isEmpty { out.append(0x0a) }
                calls.append(ReplayCall(label: obj["label"] as? String ?? "", cmd: obj["cmd"] as? String ?? "",
                                        args: obj["args"] as? [String] ?? [], status: Int32(obj["status"] as? Int ?? 0),
                                        stdout: out, stderr: obj["stderr"] as? String ?? "",
                                        input: (obj["inputB64"] as? String).flatMap { Data(base64Encoded: $0) }))
            default:
                break
            }
        }
        self.init(calls: calls, watch: watch, note: note, helperVersion: helper)
    }

    public func call(labelled label: String) -> ReplayCall? { calls.first { $0.label == label } }

    /// Every `sessions` event of the recording in order.
    public var sessionEvents: [Event] { watch.map(\.event).filter { $0.type == "sessions" } }

    /// The newest recorded version of each session key, in first-seen order.
    public var latestSessions: [Session] {
        var order: [String] = []
        var by: [String: Session] = [:]
        for e in sessionEvents {
            for s in e.sessions {
                if by[s.key] == nil { order.append(s.key) }
                by[s.key] = s
            }
        }
        return order.compactMap { by[$0] }
    }

    /// Distinct recorded session objects (by key, state and what it waits for), from the watch
    /// stream and from the recorded `sessions` responses, in the order they appeared.
    public var allSessionVersions: [Session] {
        var seen = Set<String>()
        var out: [Session] = []
        var lists = sessionEvents.map(\.sessions)
        for c in calls where c.cmd == "sessions" && c.status == 0 {
            if let d = try? JSONDecoder().decode(SessionsEnvelope.self, from: c.stdout) { lists.append(d.sessions ?? []) }
        }
        for l in lists {
            for s in l where seen.insert("\(s.key)/\(s.state)/\(s.waitingFor ?? "")").inserted { out.append(s) }
        }
        return out
    }

    /// All outbox items announced in the recording, once each.
    public var outboxItems: [OutboxItem] {
        var seen = Set<String>()
        var out: [OutboxItem] = []
        for e in watch.map(\.event) where e.type == "outbox" {
            for i in e.items where seen.insert(i.id).inserted { out.append(i) }
        }
        return out
    }

    /// The recorded call that best answers `cmd args…`. Candidates are scored on `--session` (5),
    /// `--action` (4), `--name` (3), `--mode` (2) and on passing a path or text (1): equal values add the weight,
    /// different ones subtract it. The first call wins a tie.
    func best(cmd: String, args: [String]) -> ReplayCall? {
        func opt(_ a: [String], _ o: String) -> String? {
            a.firstIndex(of: o).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil }
        }
        func kind(_ a: [String]) -> String { a.contains("--path") ? "paths" : (a.contains("--text") ? "text" : "") }
        func score(_ c: ReplayCall) -> Int {
            var n = 0
            for (o, w) in [("--session", 5), ("--action", 4), ("--name", 3), ("--mode", 2)] {
                if let want = opt(args, o), let have = opt(c.args, o) { n += want == have ? w : -w }
            }
            if kind(args) == kind(c.args) { n += 1 } else { n -= 1 }
            if cmd == "fetch" || cmd == "ack", let want = args.first, let have = c.args.first { n += want == have ? 10 : 0 }
            return n
        }
        let candidates = calls.filter { $0.cmd == cmd }
        return candidates.max { score($0) < score($1) }
    }
}

public enum ShellWords {
    /// Splits a command line made by `ShellQuote` (single quotes, `"$HOME"` words) into words.
    public static func split(_ line: String) -> [String] {
        var words: [String] = []
        var cur = ""
        var inWord = false
        var i = line.startIndex
        while i < line.endIndex {
            let c = line[i]
            switch c {
            case "'":
                inWord = true
                i = line.index(after: i)
                while i < line.endIndex, line[i] != "'" {
                    cur.append(line[i])
                    i = line.index(after: i)
                }
            case "\"":
                inWord = true
                i = line.index(after: i)
                while i < line.endIndex, line[i] != "\"" {
                    cur.append(line[i])
                    i = line.index(after: i)
                }
            case "\\":
                inWord = true
                let n = line.index(after: i)
                if n < line.endIndex {
                    cur.append(line[n])
                    i = n
                }
            case " ", "\t", "\n":
                if inWord { words.append(cur) }
                cur = ""
                inWord = false
            default:
                inWord = true
                cur.append(c)
            }
            if i < line.endIndex { i = line.index(after: i) }
        }
        if inWord { words.append(cur) }
        return words
    }
}

/// Plays a recording. `run` answers with the recorded response of the same command (best match by
/// session, action and mode); `stream` replays the recorded `watch` lines with their original
/// spacing, each gap capped at `maxGap` seconds. After the last line the stream stays open.
public final class ReplayTransport: Transport, @unchecked Sendable {
    public let fixture: ReplayFixture
    private let maxGap: Double

    public init(fixture: ReplayFixture, maxGap: Double = 0.25) {
        self.fixture = fixture
        self.maxGap = maxGap
    }

    /// (helper command, its arguments) from `[env K=V…] <path> cmd args…`.
    static func parse(_ commandLine: String) -> (cmd: String, args: [String])? {
        let words = ShellWords.split(commandLine)
        guard let i = words.firstIndex(where: { $0.hasSuffix("sessiondrop") }), i + 1 < words.count else { return nil }
        return (words[i + 1], Array(words[(i + 2)...]))
    }

    public func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        if commandLine.contains("uname -sm") {
            return ProcessResult(status: 0, stdout: Data("Linux x86_64\n".utf8))
        }
        guard let (cmd, rawArgs) = ReplayTransport.parse(commandLine) else {
            throw SessionDropError.local("replay: nothing recorded for: \(commandLine)")
        }
        var args = rawArgs
        // the recordings were made with `--text <t>`; the client now sends the text on stdin
        if args.contains("--input-json"), case let .data(d) = input,
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], o["text"] != nil {
            args.append("--text")
        }
        guard let call = fixture.best(cmd: cmd, args: args) else {
            throw SessionDropError.local("replay: nothing recorded for: \(commandLine)")
        }
        if case let .file(url) = output {
            if call.status == 0 { try call.stdout.write(to: url) }
            return ProcessResult(status: call.status, stdout: Data(), stderr: call.stderr)
        }
        return ProcessResult(status: call.status, stdout: call.stdout, stderr: call.stderr)
    }

    public func stream(_ commandLine: String) throws -> LineStream {
        guard ReplayTransport.parse(commandLine)?.cmd == "watch" else {
            throw SessionDropError.local("replay: only watch can be streamed")
        }
        let (stream, cont) = AsyncThrowingStream<String, Error>.makeStream()
        let lines = fixture.watch
        let gap = maxGap
        let task = Task {
            var last = lines.first?.atMs ?? 0
            for l in lines {
                let d = min(Double(max(l.atMs - last, 0)) / 1000, gap)
                last = l.atMs
                if d > 0 { try? await Task.sleep(nanoseconds: UInt64(d * 1_000_000_000)) }
                if Task.isCancelled { return }
                cont.yield(l.raw)
            }
            // a real watch keeps pinging; the replay just stays open
        }
        let cancel: @Sendable () -> Void = {
            task.cancel()
            cont.finish()
        }
        cont.onTermination = { _ in task.cancel() }
        return LineStream(lines: stream, cancel: cancel)
    }
}
