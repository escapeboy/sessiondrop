import Foundation
import XCTest
@testable import SessionDropCore

/// The expected texts are Bulgarian (docs/design.md); every test starts in Bulgarian, whatever the
/// language of the machine that runs it. A test of English text sets `.en` itself.
class SessionDropTestCase: XCTestCase {
    override func setUp() {
        super.setUp()
        UILanguage.current = .bg
    }
}

enum Fixture {
    static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: dir.appendingPathComponent(name))
    }
}

func tempDir(_ name: String = "t") throws -> URL {
    let d = FileManager.default.temporaryDirectory
        .appendingPathComponent("sessiondropcore-\(name)-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

/// Runs command lines with the local /bin/sh: what ssh does on the remote side.
struct LocalShellTransport: Transport {
    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        try await ProcessRunner.run("/bin/sh", ["-c", commandLine], input: input, output: output)
    }

    func stream(_ commandLine: String) throws -> LineStream {
        try LineStream.spawn("/bin/sh", ["-c", commandLine]) { status, err in
            SessionDropError.protocolViolation("exit \(status): \(err)")
        }
    }
}

/// A transport whose answers are scripted per helper command (the word after the helper path).
final class ScriptedTransport: Transport, @unchecked Sendable {
    struct Call {
        var line: String
        var command: String
        var input: Data?
    }

    typealias Handler = @Sendable (_ command: String, _ line: String, _ input: Data?) throws -> ProcessResult
    typealias Streamer = @Sendable (_ attempt: Int) throws -> LineStream

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var streams = 0
    var handler: Handler
    var streamer: Streamer
    /// Called with every call, at the moment it happens (lets a test look at other state then).
    var observe: (@Sendable (Call) -> Void)?

    init(handler: @escaping Handler,
         streamer: @escaping Streamer = { _ in throw SessionDropError.connection("no stream scripted") }) {
        self.handler = handler
        self.streamer = streamer
    }

    var calls: [Call] { lock.withLock { _calls } }
    func commands() -> [String] { calls.map(\.command) }

    static func command(of line: String) -> String {
        // "env K=V <path> cmd …" or "<path> cmd …": the helper command is the word after the path
        let words = line.split(separator: " ").map(String.init)
        guard let i = words.firstIndex(where: { $0.hasSuffix("sessiondrop") || $0.hasSuffix("sessiondrop'") }), i + 1 < words.count
        else { return line }
        return words[i + 1]
    }

    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        var inData: Data?
        switch input {
        case .none: break
        case let .data(d): inData = d
        case let .file(u): inData = try Data(contentsOf: u)
        }
        let call = Call(line: commandLine, command: ScriptedTransport.command(of: commandLine), input: inData)
        lock.withLock { _calls.append(call) }
        observe?(call)
        var r = try handler(call.command, commandLine, inData)
        if case let .file(u) = output {
            try r.stdout.write(to: u)
            r.stdout = Data()
        }
        return r
    }

    func stream(_ commandLine: String) throws -> LineStream {
        let n = lock.withLock { () -> Int in
            streams += 1
            _calls.append(Call(line: commandLine, command: "watch", input: nil))
            return streams
        }
        return try streamer(n)
    }

}

extension ProcessResult {
    static func ok(_ json: String) -> ProcessResult {
        ProcessResult(status: 0, stdout: Data((json + "\n").utf8))
    }
}

/// A LineStream fed from a list of lines, then ending with `end` (nil = clean EOF).
func scriptedStream(_ lines: [String], end: Error? = nil, hold: Bool = false) -> LineStream {
    let (s, c) = AsyncThrowingStream<String, Error>.makeStream()
    for l in lines { c.yield(l) }
    if !hold {
        if let end { c.finish(throwing: end) } else { c.finish() }
    }
    return LineStream(lines: s, cancel: { c.finish() })
}
