import Foundation
import XCTest
@testable import SessionDropCore

/// Verifier findings D1–D4 (docs/results/phase-2-verification.md).
final class RepairTests: SessionDropTestCase {
    func helperScript(_ v: String) -> String {
        "#!/bin/sh\nif [ \"$1\" = version ]; then echo '{\"adapter\":\"x\",\"helper\":\"\(v)\",\"protocol\":1,\"v\":1}'; else exit 2; fi\n"
    }

    func bundle(_ content: (String) -> Data, version: String = "0.2.0") throws -> HelperBundle {
        let d = try tempDir("bundle")
        for p in ["linux-amd64", "linux-arm64", "darwin-arm64"] {
            let f = d.appendingPathComponent("sessiondrop-\(p)")
            try content(p).write(to: f)
        }
        return HelperBundle(directory: d, version: version)
    }

    /// A machine with a working 0.1.0 helper at `<dir>/sessiondrop`.
    func machineWithOldHelper() throws -> (dir: URL, path: String) {
        let dir = try tempDir("remote")
        let path = dir.appendingPathComponent("sessiondrop").path
        try helperScript("0.1.0").write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return (dir, path)
    }

    func assertOldHelperIntact(_ m: (dir: URL, path: String), file: StaticString = #filePath, line: UInt = #line) async throws {
        let r = try await ProcessRunner.run(m.path, ["version"])
        XCTAssertEqual(r.status, 0, file: file, line: line)
        XCTAssertTrue(String(decoding: r.stdout, as: UTF8.self).contains("\"0.1.0\""), file: file, line: line)
        let left = try FileManager.default.contentsOfDirectory(atPath: m.dir.path).filter { $0 != "sessiondrop" }
        XCTAssertEqual(left, [], "staged upload removed", file: file, line: line)
    }

    // MARK: D1

    func testWrongPlatformBinaryLeavesOldHelperWorking() async throws {
        let m = try machineWithOldHelper()
        // a binary for another platform: the kernel cannot run it
        let b = try bundle { _ in Data([0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0] + [UInt8](repeating: 0xcc, count: 4000)) }
        let boot = Bootstrapper(transport: LocalShellTransport(), location: HelperLocation(path: m.path), bundle: b)
        do {
            _ = try await boot.ensure()
            XCTFail("expected bootstrap error")
        } catch let SessionDropError.bootstrap(msg) {
            XCTAssertTrue(msg.contains("old helper kept"), msg)
        }
        try await assertOldHelperIntact(m)
    }

    /// Cuts every streamed upload short, like a connection that drops mid-transfer.
    struct TruncatingTransport: Transport {
        let inner = LocalShellTransport()
        let scratch: URL
        func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
            if case let .file(u) = input {
                let d = try Data(contentsOf: u)
                let cut = scratch.appendingPathComponent(UUID().uuidString)
                try d.prefix(d.count / 2).write(to: cut)
                return try await inner.run(commandLine, input: .file(cut), output: output)
            }
            return try await inner.run(commandLine, input: input, output: output)
        }
        func stream(_ commandLine: String) throws -> LineStream { try inner.stream(commandLine) }
    }

    func testTruncatedUploadLeavesOldHelperWorking() async throws {
        let m = try machineWithOldHelper()
        let b = try bundle { _ in Data(self.helperScript("0.2.0").utf8 + [UInt8](repeating: 0x23, count: 3000)) }
        let boot = Bootstrapper(transport: TruncatingTransport(scratch: try tempDir("cut")),
                                location: HelperLocation(path: m.path), bundle: b)
        do {
            _ = try await boot.ensure()
            XCTFail("expected bootstrap error")
        } catch let SessionDropError.bootstrap(msg) {
            XCTAssertTrue(msg.contains("upload corrupted"), msg)
        }
        try await assertOldHelperIntact(m)
    }

    func testWrongVersionInBundleLeavesOldHelperWorking() async throws {
        let m = try machineWithOldHelper()
        let b = try bundle { _ in Data(self.helperScript("0.1.5").utf8) }
        let boot = Bootstrapper(transport: LocalShellTransport(), location: HelperLocation(path: m.path), bundle: b)
        do {
            _ = try await boot.ensure()
            XCTFail("expected bootstrap error")
        } catch let SessionDropError.bootstrap(msg) {
            XCTAssertTrue(msg.contains("reports 0.1.5"), msg)
        }
        try await assertOldHelperIntact(m)
    }

    // MARK: D2

    func testHelperKilledBySignalIsReplaced() async throws {
        for sig in ["BUS", "KILL"] {
            let dir = try tempDir("remote")
            let path = dir.appendingPathComponent("sessiondrop").path
            try "#!/bin/sh\nkill -\(sig) $$\n".write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            let b = try bundle { _ in Data(self.helperScript("0.2.0").utf8) }
            let r = try await Bootstrapper(transport: LocalShellTransport(), location: HelperLocation(path: path),
                                           bundle: b).ensure()
            XCTAssertEqual(r.action, "replaced", sig)
            XCTAssertTrue(r.previous?.contains("killed by signal") ?? false, r.previous ?? "nil")
            XCTAssertEqual(r.version, "0.2.0")
        }
    }

    /// A stand-in `ssh` that behaves like OpenSSH when the remote command is killed by a signal:
    /// exit 255. A `down` file next to it imitates a dropped link (every call fails).
    func fakeSSH() throws -> SSHTransport {
        let d = try tempDir("ssh")
        let fake = d.appendingPathComponent("ssh")
        try """
        #!/bin/sh
        for a; do last=$a; done
        if [ -e "${0%/*}/down" ]; then echo 'ssh: connect to host x port 22: Connection refused' >&2; exit 255; fi
        /bin/sh -c "$last"
        rc=$?
        [ $rc -ge 128 ] && exit 255
        exit $rc

        """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        return SSHTransport(config: SSHConfig(host: "h", sshPath: fake.path, controlDir: d.appendingPathComponent("cm").path))
    }

    func testSignalDeathIsNotAConnectionError() async throws {
        let t = try fakeSSH()
        do {
            _ = try await t.run("kill -9 $$")
            XCTFail("expected an error")
        } catch let e as SessionDropError {
            guard case .remoteFailure = e else { return XCTFail("got \(e)") }
        }
        try Data().write(to: URL(fileURLWithPath: t.config.sshPath).deletingLastPathComponent().appendingPathComponent("down"))
        do {
            _ = try await t.run("echo hi")
            XCTFail("expected an error")
        } catch let e as SessionDropError {
            guard case .connection = e else { return XCTFail("got \(e)") }
        }
    }

    func testCrashingHelperIsRepairedOverSSH() async throws {
        let dir = try tempDir("remote")
        let path = dir.appendingPathComponent("sessiondrop").path
        try "#!/bin/sh\nkill -BUS $$\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        let t = try fakeSSH()
        let loc = HelperLocation(path: path)
        do {
            _ = try await HelperClient(transport: t, location: loc).version()
            XCTFail("expected an error")
        } catch let e as SessionDropError {
            guard case .remoteFailure = e else { return XCTFail("crash must not look like a lost connection: \(e)") }
        }
        let b = try bundle { _ in Data(self.helperScript("0.2.0").utf8) }
        let r = try await Bootstrapper(transport: t, location: loc, bundle: b).ensure()
        XCTAssertEqual(r.action, "replaced")
        let after = try await HelperClient(transport: t, location: loc).version()
        XCTAssertEqual(after.helper, "0.2.0")
    }

    // MARK: D3

    func testPartialUploadPutsUploadedPathsOnClipboard() async throws {
        let t = ScriptedTransport { cmd, line, input in
            switch cmd {
            case "recv" where line.contains("--name bad.txt"):
                return ProcessResult(status: 5, stdout: Data(#"{"error":{"code":5,"message":"recv: disk full"},"v":1}"#.utf8))
            case "recv":
                return .ok(#"{"path":"/w/inbox/good.txt","size":1,"sha256":"\#(SHA256.hex(input ?? Data()))","v":1}"#)
            default:
                return .ok(#"{"level":"T","v":1}"#)
            }
        }
        let clip = FakeClipboard()
        let a = Actions(helper: HelperClient(transport: t), clipboard: clip, scratchDir: try tempDir("s"))
        let dir = try tempDir("in")
        let good = dir.appendingPathComponent("good.txt"), bad = dir.appendingPathComponent("bad.txt")
        try Data("g".utf8).write(to: good)
        try Data("b".utf8).write(to: bad)
        let r = try await a.drop(files: [good, bad], session: "s_1")
        XCTAssertEqual(r.level, "C")
        XCTAssertEqual(r.uploaded.map(\.path), ["/w/inbox/good.txt"])
        XCTAssertEqual(clip.writes, ["/w/inbox/good.txt"])
        XCTAssertEqual(r.failed?.map(\.path), [bad.path])
        XCTAssertTrue(r.failed?.first?.error.contains("disk full") ?? false)
        XCTAssertFalse(t.commands().contains("deliver"), "half a drop is not delivered")

        do {
            _ = try await a.drop(files: [bad], session: "s_1")
            XCTFail("all failed: expected the upload error")
        } catch let SessionDropError.helper(code, _, _, _) {
            XCTAssertEqual(code, 5)
        }
    }

    // MARK: D4

    func testLedgerSurvivesRestartAfterLostAck() async throws {
        let content = "AAA"
        let item = OutboxItem(id: "20261219-100000-aaaaaaaa", session: "s_1", sessionName: "x", machine: "devbox",
                              name: "r.txt", size: 3, sha256: SHA256.hex(Data(content.utf8)))
        let ackFails = Box(true)
        let t = ScriptedTransport { cmd, _, _ in
            switch cmd {
            case "fetch": return ProcessResult(status: 0, stdout: Data(content.utf8))
            case "ack":
                if ackFails.value { throw SessionDropError.connection("lost") }
                return .ok(#"{"acked":true,"v":1}"#)
            default: return ProcessResult(status: 2)
            }
        }
        let root = try tempDir("recv")
        let ledger = try tempDir("state").appendingPathComponent("sub/received-devbox.json")
        let first = Receiver(root: root, helper: HelperClient(transport: t), ledger: ledger)
        do {
            _ = try await first.handle(item, machine: "devbox")
            XCTFail("ack should fail")
        } catch {}
        let mode = try FileManager.default.attributesOfItem(atPath: ledger.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)

        ackFails.value = false
        let restarted = Receiver(root: root, helper: HelperClient(transport: t), ledger: ledger)
        let r = try await restarted.handle(item, machine: "devbox")
        XCTAssertTrue(r.duplicate)
        XCTAssertEqual(t.commands().filter { $0 == "fetch" }.count, 1, "not fetched again")
        XCTAssertEqual(t.commands().filter { $0 == "ack" }.count, 2, "acked again")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("devbox/x").path),
                       ["r.txt"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: ledger.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["received-devbox.json"])
    }
}
