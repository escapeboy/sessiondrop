import Foundation
import XCTest
@testable import SessionDropCore

final class ActionsTests: SessionDropTestCase {
    /// Fake helper: recv answers with a path from the --name, deliver with `deliverResult`.
    func transport(deliver: @escaping @Sendable () -> ProcessResult) -> ScriptedTransport {
        ScriptedTransport { cmd, line, input in
            switch cmd {
            case "recv":
                let name = line.components(separatedBy: "--name ").last!.split(separator: " ").first!
                    .trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                let sha = SHA256.hex(input ?? Data())
                return .ok(#"{"path":"/w/.sessiondrop/inbox/20261219-000000-\#(name)","size":\#(input?.count ?? 0),"sha256":"\#(sha)","fallback":false,"v":1}"#)
            case "deliver":
                return deliver()
            default:
                return ProcessResult(status: 2, stdout: Data(#"{"error":{"code":2,"message":"?"},"v":1}"#.utf8))
            }
        }
    }

    func setup(_ content: ClipboardContent = .empty,
               deliver: @escaping @Sendable () -> ProcessResult = { .ok(#"{"level":"T","v":1}"#) })
        throws -> (Actions, ScriptedTransport, FakeClipboard) {
        let t = transport(deliver: deliver)
        let clip = FakeClipboard(content)
        let a = Actions(helper: HelperClient(transport: t), clipboard: clip, scratchDir: try tempDir("scratch"),
                        now: { Date(timeIntervalSince1970: 1_766_140_000) })
        return (a, t, clip)
    }

    func file(_ name: String, _ content: String) throws -> URL {
        let f = try tempDir("in").appendingPathComponent(name)
        try Data(content.utf8).write(to: f)
        return f
    }

    func testDropUploadsThenClipboardThenDeliver() async throws {
        let (a, t, clip) = try setup()
        let seen = Box<[String]>([])
        t.observe = { call in if call.command == "deliver" { seen.value = clip.writes } }
        let f1 = try file("a.txt", "one"), f2 = try file("b.png", "two")
        let r = try await a.drop(files: [f1, f2], session: "s_1")
        XCTAssertEqual(t.commands(), ["recv", "recv", "deliver"])
        XCTAssertEqual(r.level, "T")
        XCTAssertEqual(r.uploaded.count, 2)
        let paths = r.uploaded.map(\.path).joined(separator: " ")
        XCTAssertEqual(r.clipboard, paths)
        XCTAssertEqual(seen.value, [paths], "clipboard holds the paths before deliver runs (principle 3)")
        let deliverLine = t.calls.last!.line
        XCTAssertTrue(deliverLine.contains("--action paste"))
        XCTAssertTrue(deliverLine.contains("--path /w/.sessiondrop/inbox/20261219-000000-a.txt"))
        // recv got the bytes and the locally computed sha256
        XCTAssertEqual(t.calls[0].input, Data("one".utf8))
        XCTAssertTrue(t.calls[0].line.contains(SHA256.hex(Data("one".utf8))))
    }

    func testFolderIsRefusedBeforeAnyUpload() async throws {
        let (a, t, _) = try setup()
        let f = try file("a.txt", "x")
        let dir = try tempDir("folder")
        do {
            _ = try await a.drop(files: [f, dir], session: "s_1")
            XCTFail("expected folder error")
        } catch let SessionDropError.folderNotSupported(p) {
            XCTAssertEqual(p, dir.path)
            XCTAssertEqual("\(SessionDropError.folderNotSupported(p))", "Папки не се поддържат: \(p)")
        }
        XCTAssertEqual(t.commands(), [])
    }

    func testUndeliverableKeepsUploadAndIsLevelC() async throws {
        let (a, t, clip) = try setup(deliver: {
            ProcessResult(status: 4, stdout: Data(#"{"error":{"code":4,"message":"deliver: level S unavailable: no-socket"},"level":"C","reason":"no-socket","v":1}"#.utf8))
        })
        let r = try await a.drop(files: [try file("a.txt", "x")], session: "s_1", action: .send)
        XCTAssertEqual(t.commands(), ["recv", "deliver"])
        XCTAssertTrue(t.calls[1].line.contains("--action send"))
        XCTAssertEqual(r.level, "C")
        XCTAssertEqual(r.reason, "no-socket")
        XCTAssertNotNil(r.deliverError)
        XCTAssertEqual(r.uploaded.count, 1)
        XCTAssertEqual(clip.writes, [r.uploaded[0].path])
    }

    func testPasteShortTextGoesAsText() async throws {
        let (a, t, clip) = try setup(.text("hello it's me"))
        let r = try await a.paste(session: "s_1")
        XCTAssertEqual(t.commands(), ["deliver"])
        XCTAssertFalse(t.calls[0].line.contains("hello"), "the text is not in the ssh command line")
        XCTAssertTrue(t.calls[0].line.contains("--input-json"))
        XCTAssertEqual(try deliverInput(t.calls[0]).text, "hello it's me")
        XCTAssertEqual(r.level, "T")
        XCTAssertNil(r.clipboard)
        XCTAssertEqual(clip.writes, [], "the clipboard keeps the user's text")
    }

    func testPasteLongTextGoesAsMarkdownFile() async throws {
        let long = String(repeating: "ж", count: Actions.longText + 1)
        let (a, t, _) = try setup(.text(long))
        let r = try await a.paste(session: "s_1")
        XCTAssertEqual(t.commands(), ["recv", "deliver"])
        XCTAssertTrue(t.calls[0].line.contains("--name text-"))
        XCTAssertTrue(t.calls[0].line.contains(".md"))
        XCTAssertEqual(t.calls[0].input, Data(long.utf8))
        XCTAssertFalse(t.calls[1].line.contains("--text"))
        XCTAssertEqual(r.uploaded.count, 1)
    }

    func testPasteExactly4000IsText() async throws {
        let (a, t, _) = try setup(.text(String(repeating: "x", count: Actions.longText)))
        _ = try await a.paste(session: "s_1")
        XCTAssertEqual(t.commands(), ["deliver"])
    }

    func testPasteImageBecomesClipboardPNG() async throws {
        let png = Data([0x89, 0x50, 0x4e, 0x47, 1, 2, 3])
        let (a, t, _) = try setup(.image(png))
        let r = try await a.paste(session: "s_1")
        XCTAssertEqual(t.commands(), ["recv", "deliver"])
        XCTAssertTrue(t.calls[0].line.contains("--name clipboard-"), t.calls[0].line)
        XCTAssertTrue(t.calls[0].line.contains(".png"))
        XCTAssertEqual(t.calls[0].input, png)
        XCTAssertTrue(r.uploaded[0].path.hasSuffix(".png"))
    }

    func testPasteFilesIsDrop() async throws {
        let (a, t, _) = try setup(.files([try file("c.txt", "c")]))
        _ = try await a.paste(session: "s_1")
        XCTAssertEqual(t.commands(), ["recv", "deliver"])
    }

    func testSendUsesSendActionAndNote() async throws {
        let (a, t, _) = try setup(.files([try file("c.txt", "c")]), deliver: { .ok(#"{"level":"S","held":"no","v":1}"#) })
        let r = try await a.send(session: "s_1", note: "look")
        XCTAssertTrue(t.calls[1].line.contains("--action send"))
        XCTAssertFalse(t.calls[1].line.contains("look"), "the note is not in the ssh command line")
        XCTAssertEqual(try deliverInput(t.calls[1]).note, "look")
        XCTAssertEqual(r.level, "S")
        XCTAssertEqual(r.held, "no")
    }

    func testEmptyClipboard() async throws {
        let (a, t, _) = try setup(.empty)
        do {
            _ = try await a.paste(session: "s_1")
            XCTFail("expected nothingToSend")
        } catch SessionDropError.nothingToSend {}
        XCTAssertEqual(t.commands(), [])
        _ = try await a.send(session: "s_1", note: "only a note")
        XCTAssertEqual(t.commands(), ["deliver"])
    }
}

func deliverInput(_ c: ScriptedTransport.Call) throws -> DeliverInput {
    try JSONDecoder().decode(DeliverInput.self, from: try XCTUnwrap(c.input))
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
