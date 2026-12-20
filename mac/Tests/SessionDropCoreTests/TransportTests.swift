import Foundation
import XCTest
@testable import SessionDropCore

final class SHA256Tests: SessionDropTestCase {
    func testVectors() {
        XCTAssertEqual(SHA256.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256.hex(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(SHA256.hex(Data(repeating: 0x61, count: 1_000_000)),
                       "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    func testChunkingDoesNotMatter() {
        let data = Data((0..<1000).map { UInt8($0 % 251) })
        let whole = SHA256.hex(data)
        for size in [1, 7, 63, 64, 65, 129] {
            var s = SHA256()
            var i = 0
            while i < data.count {
                s.update(data[i..<min(i + size, data.count)])
                i += size
            }
            XCTAssertEqual(SHA256.toHex(s.finalize()), whole, "chunk \(size)")
        }
    }

    func testFile() throws {
        let d = try tempDir()
        let f = d.appendingPathComponent("x")
        try Data("hello\n".utf8).write(to: f)
        let (h, n) = try SHA256.hex(fileAt: f)
        XCTAssertEqual(h, "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03")
        XCTAssertEqual(n, 6)
    }
}

final class ShellQuoteTests: SessionDropTestCase {
    static let hard = ["plain", "with space", "it's", "\"double\"", "$HOME", "`id`", "a;b", "a|b&c", "Кирилица и пробел",
                       "*", "~", "=x", "-n", "", "new\nline", "back\\slash", "%1", "{a,b}", "!bang"]

    /// Every argument survives the remote shell unchanged (what ssh does with the joined line).
    func testRoundTripThroughShell() async throws {
        let line = "printf '%s\\0' " + ShellQuote.join(Self.hard)
        let r = try await ProcessRunner.run("/bin/sh", ["-c", line])
        XCTAssertEqual(r.status, 0, r.stderr)
        var parts = r.stdout.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        parts.removeLast() // after the final NUL
        XCTAssertEqual(parts, Self.hard)
    }

    func testTildePath() async throws {
        XCTAssertEqual(ShellQuote.path("~/.cache/p d/sessiondrop"), "\"$HOME\"/'.cache/p d/sessiondrop'")
        XCTAssertEqual(ShellQuote.path("/abs/sessiondrop"), "/abs/sessiondrop")
        let r = try await ProcessRunner.run("/bin/sh", ["-c", "printf %s " + ShellQuote.path("~/a b")])
        let home = ProcessInfo.processInfo.environment["HOME"] ?? ""
        XCTAssertEqual(String(decoding: r.stdout, as: UTF8.self), home + "/a b")
    }

    func testHelperCommandLine() {
        let loc = HelperLocation(path: "~/.cache/sessiondrop-e2e/bin/sessiondrop", environment: ["SESSIONDROP_HOME=/tmp/x y"])
        XCTAssertEqual(loc.commandLine(["deliver", "--text", "it's $x"]),
                       "env 'SESSIONDROP_HOME=/tmp/x y' \"$HOME\"/.cache/sessiondrop-e2e/bin/sessiondrop deliver --text 'it'\\''s $x'")
    }
}

final class TransportTests: SessionDropTestCase {
    func testSSHArguments() {
        let cfg = SSHConfig(host: "sessiondrop-devbox", extraOptions: ["-F", "/cfg"], controlDir: "/c")
        let args = cfg.arguments(for: "sessiondrop version")
        XCTAssertEqual(Array(args.suffix(4)), ["-T", "--", "sessiondrop-devbox", "sessiondrop version"])
        let joined = args.joined(separator: " ")
        XCTAssertTrue(cfg.controlPath.hasPrefix("/c/"))
        XCTAssertEqual(cfg.controlPath.count, 3 + 16)
        for o in ["ControlMaster=auto", "ControlPath=\(cfg.controlPath)", "ControlPersist=60", "BatchMode=yes",
                  "ServerAliveInterval=15", "ServerAliveCountMax=3"] {
            XCTAssertTrue(joined.contains(o), o)
        }
        XCTAssertLessThan(args.firstIndex(of: "-F")!, args.firstIndex(of: "sessiondrop-devbox")!)
        XCTAssertEqual(cfg.controlArguments("check").suffix(4), ["-O", "check", "--", "sessiondrop-devbox"])
    }

    /// The v0.2.0 path for user "katsarov" was 89 bytes and ssh failed with "unix_listener: path ... too long".
    func testControlPathFitsTheSocketLimit() {
        let home = "/Users/katsarov/Library/Caches/SessionDrop/cm"
        let a = SSHConfig(host: "friday", controlDir: home)
        XCTAssertLessThanOrEqual(a.controlPath.utf8.count + 17, 103)
        XCTAssertNotEqual(a.controlPath, SSHConfig(host: "jarvis", controlDir: home).controlPath)
        XCTAssertNotEqual(a.controlPath, SSHConfig(host: "friday", extraOptions: ["-F", "/x"], controlDir: home).controlPath)

        let long = SSHConfig(host: "friday", controlDir: "/Users/" + String(repeating: "u", count: 40) + "/Library/Caches/SessionDrop/cm")
        XCTAssertEqual(long.controlPath, "none")
        let joined = long.arguments(for: "true").joined(separator: " ")
        XCTAssertTrue(joined.contains("ControlMaster=no"))
        XCTAssertTrue(joined.contains("ControlPath=none"))
        XCTAssertFalse(joined.contains("ControlPersist"))
    }

    func testRunnerStdinFileStdoutFileAndStatus() async throws {
        let d = try tempDir()
        let inF = d.appendingPathComponent("in"), outF = d.appendingPathComponent("out")
        try Data("payload".utf8).write(to: inF)
        let r = try await ProcessRunner.run("/bin/sh", ["-c", "cat; echo oops >&2; exit 3"], input: .file(inF),
                                            output: .file(outF))
        XCTAssertEqual(r.status, 3)
        XCTAssertEqual(r.stderr, "oops\n")
        XCTAssertEqual(try String(contentsOf: outF, encoding: .utf8), "payload")
        let r2 = try await ProcessRunner.run("/bin/sh", ["-c", "wc -c"], input: .data(Data(count: 300_000)))
        XCTAssertEqual(String(decoding: r2.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                       "300000")
    }

    func testLineStream() async throws {
        let s = try LineStream.spawn("/bin/sh", ["-c", "printf 'a\\nb\\nc'; exit 0"]) { st, _ in
            SessionDropError.local("\(st)")
        }
        var got: [String] = []
        for try await l in s.lines { got.append(l) }
        XCTAssertEqual(got, ["a", "b", "c"])

        let f = try LineStream.spawn("/bin/sh", ["-c", "echo x; echo bad >&2; exit 255"]) { st, err in
            SessionDropError.connection("\(st) \(err)")
        }
        var lines: [String] = []
        do {
            for try await l in f.lines { lines.append(l) }
            XCTFail("expected failure")
        } catch let SessionDropError.connection(m) {
            XCTAssertEqual(lines, ["x"])
            XCTAssertTrue(m.contains("255"))
            XCTAssertTrue(m.contains("bad"))
        }
    }

    func testLineStreamCancelClosesStdin() async throws {
        // like `sessiondrop watch`: runs until stdin reaches EOF
        let s = try LineStream.spawn("/bin/sh", ["-c", "echo ready; cat >/dev/null; echo bye"]) { st, _ in
            SessionDropError.local("exit \(st)")
        }
        var got: [String] = []
        do {
            for try await l in s.lines {
                got.append(l)
                if l == "ready" { s.cancel() }
            }
        } catch {}
        XCTAssertEqual(got.first, "ready")
    }

    /// SSHTransport with a stand-in `ssh` that runs the last argument with sh: checks that the
    /// command line survives, stdin is streamed, and exit 255 becomes a connection error.
    func testSSHTransportWithFakeSSH() async throws {
        let d = try tempDir()
        let fake = d.appendingPathComponent("ssh")
        try "#!/bin/sh\nfor a; do last=$a; done\nif [ -e \"${0%/*}/down\" ]; then echo 'ssh: connect: refused' >&2; exit 255; fi\nexec /bin/sh -c \"$last\"\n"
            .write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let t = SSHTransport(config: SSHConfig(host: "h", sshPath: fake.path, controlDir: d.appendingPathComponent("cm").path))
        let r = try await t.run("printf %s " + ShellQuote.quote("it's ok"))
        XCTAssertEqual(String(decoding: r.stdout, as: UTF8.self), "it's ok")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: d.appendingPathComponent("cm").path, isDirectory: &isDir))
        try Data().write(to: d.appendingPathComponent("down"))
        do {
            _ = try await t.run("echo hi")
            XCTFail("expected connection error")
        } catch let SessionDropError.connection(m) {
            XCTAssertTrue(m.contains("refused"))
        }
    }
}

final class ConcurrentProcessTests: SessionDropTestCase {
    /// Regression (phase-2 e2e): a fetch run while `watch` streams in the same process hung until
    /// the watch ended. A short command must finish while a long stream is still open.
    /// The stream child closes every inherited fd above 2 at start, as OpenSSH does (closefrom).
    /// On Linux, swift-corelibs-foundation then blocks its process-manager thread in waitpid()
    /// for that child, and no other child's exit is noticed until it ends.
    func testShortCommandWhileStreamIsOpen() async throws {
        let closefrom = "i=3; while [ $i -lt 64 ]; do eval \"exec $i>&-\"; i=$((i+1)); done; echo ready; cat >/dev/null"
        let s = try LineStream.spawn("/bin/bash", ["-c", closefrom]) { st, _ in
            SessionDropError.local("exit \(st)")
        }
        var it = s.lines.makeAsyncIterator()
        _ = try await it.next()
        let d = try tempDir()
        for i in 0..<3 {
            let start = Date()
            let r = try await ProcessRunner.run("/bin/sh", ["-c", "echo hi; echo err >&2"],
                                                output: .file(d.appendingPathComponent("o\(i)")))
            XCTAssertEqual(r.status, 0)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2, "run \(i) took too long")
            let r2 = try await ProcessRunner.run("/bin/sh", ["-c", "echo captured"])
            XCTAssertEqual(String(decoding: r2.stdout, as: UTF8.self), "captured\n")
        }
        s.cancel()
    }
}
