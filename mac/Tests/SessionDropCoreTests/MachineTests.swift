import Foundation
import XCTest
@testable import SessionDropCore

final class MachineTests: SessionDropTestCase {
    func testBackoffSteps() {
        let b = Backoff(jitter: 0)
        XCTAssertEqual((1...8).map { b.delay(attempt: $0) }, [1, 2, 4, 8, 16, 30, 30, 30])
        let j = Backoff(jitter: 0.1)
        XCTAssertEqual(j.delay(attempt: 3, random: 0.5), 4.2, accuracy: 1e-9)
        XCTAssertLessThan(j.delay(attempt: 9, random: 0.999), 33.0001)
    }

    static func item(_ id: String, _ name: String, _ content: String) -> (OutboxItem, String) {
        let it = OutboxItem(id: id, session: "s_1", sessionName: "sessiondrop-e2e-x", machine: "devbox", name: name,
                            size: Int64(content.utf8.count), sha256: SHA256.hex(Data(content.utf8)))
        let json = String(decoding: try! JSONEncoder().encode(it), as: UTF8.self)
        return (it, json)
    }

    static func line(_ type: String, items: [String] = [], sessions: String? = nil) -> String {
        var s = #"{"v":1,"type":"\#(type)","time":"t""#
        if type == "hello" { s += #","helper":"0.2.0","machine":"devbox""# }
        if !items.isEmpty { s += #","items":[\#(items.joined(separator: ","))]"# }
        if let sessions { s += #","sessions":\#(sessions)"# }
        return s + "}"
    }

    /// Watch 1 delivers A but the connection drops before its ack; attempt 2 cannot connect;
    /// watch 3 re-announces A (unacked) together with B (sent while disconnected).
    /// Expect: backoff 1 s then 2 s, A written once and acked, B written and acked.
    func testReconnectWithBackoffLosesNothingAndWritesNothingTwice() async throws {
        let (a, aj) = Self.item("20261219-100000-aaaaaaaa", "report.txt", "AAA")
        let (b, bj) = Self.item("20261219-100100-bbbbbbbb", "report.txt", "BBB")
        let contents = [a.id: "AAA", b.id: "BBB"]
        let acks = Box<[String]>([])
        let ackFailures = Box(1)
        let t = ScriptedTransport(handler: { cmd, line, _ in
            let id = line.split(separator: " ").last.map(String.init) ?? ""
            switch cmd {
            case "fetch":
                return ProcessResult(status: 0, stdout: Data(contents[id]!.utf8))
            case "ack":
                if ackFailures.value > 0 {
                    ackFailures.value -= 1
                    throw SessionDropError.connection("connection closed")
                }
                acks.value.append(id)
                return .ok(#"{"id":"\#(id)","acked":true,"v":1}"#)
            default:
                return ProcessResult(status: 2)
            }
        }, streamer: { n in
            switch n {
            case 1:
                return scriptedStream([Self.line("hello"), Self.line("sessions", sessions: "[]"),
                                       Self.line("outbox", items: [aj])],
                                      end: SessionDropError.connection("Connection to localhost closed by remote host."))
            case 2:
                throw SessionDropError.connection("connect to host localhost port 22: Connection refused")
            default:
                return scriptedStream([Self.line("hello"), Self.line("outbox", items: [aj, bj])], hold: true)
            }
        })
        let root = try tempDir("recv")
        let helper = HelperClient(transport: t)
        let delays = Box<[Double]>([])
        let m = MachineConnection(name: "devbox", helper: helper, receiver: Receiver(root: root, helper: helper),
                                  backoff: Backoff(jitter: 0), sleeper: { d in delays.value.append(d) })
        await m.start()
        var states: [String] = []
        var received: [ReceivedFile] = []
        var failures: [String] = []
        var hellos = 0
        for await ev in m.events {
            switch ev {
            case let .state(s): states.append(s.description)
            case let .received(r): received.append(r)
            case let .receiveFailed(id, _): failures.append(id)
            case .hello: hellos += 1
            default: break
            }
            if received.count == 2 { break }
        }
        await m.stop()

        XCTAssertEqual(delays.value, [1, 2])
        XCTAssertEqual(Array(states.prefix(6)), ["connecting", "connected", "backoff(1, 1.00s)", "connecting",
                                                 "backoff(2, 2.00s)", "connecting"])
        XCTAssertEqual(states.last, "connected")
        XCTAssertEqual(hellos, 2)
        XCTAssertEqual(failures, [a.id], "first ack lost with the connection")
        XCTAssertEqual(received.map(\.id), [a.id, b.id])
        XCTAssertTrue(received[0].duplicate, "A came again: acked, not rewritten")
        XCTAssertFalse(received[1].duplicate)
        XCTAssertEqual(acks.value, [a.id, b.id])
        XCTAssertEqual(t.commands().filter { $0 == "fetch" }.count, 2, "A fetched once, B once")

        let dir = root.appendingPathComponent("devbox/sessiondrop-e2e-x")
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(files, ["report-1.txt", "report.txt"], "two items with one name: no overwrite")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("report.txt"), encoding: .utf8), "AAA")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("report-1.txt"), encoding: .utf8), "BBB")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".partial") }
        XCTAssertEqual(leftovers, [], "private partial dirs are removed")
    }

    func testSessionsCacheKeepsTimeAcrossDisconnect() async throws {
        let sess = #"[{"key":"s_1","name":"sessiondrop-e2e-x","state":"idle"}]"#
        let t = ScriptedTransport(handler: { _, _, _ in ProcessResult(status: 2) }, streamer: { n in
            if n == 1 { return scriptedStream([Self.line("hello"), Self.line("sessions", sessions: sess)],
                                              end: SessionDropError.connection("gone")) }
            throw SessionDropError.connection("refused")
        })
        let m = MachineConnection(name: "devbox", helper: HelperClient(transport: t), receiver: nil,
                                  backoff: Backoff(jitter: 0), sleeper: { _ in try await Task.sleep(nanoseconds: 1_000_000) })
        await m.start()
        var backoffs = 0
        for await ev in m.events {
            if case .state(.backoff) = ev { backoffs += 1 }
            if backoffs == 3 { break }
        }
        let cached = await m.lastSessions
        await m.stop()
        XCTAssertEqual(cached?.sessions.map(\.key), ["s_1"])
        XCTAssertNotNil(cached?.at)
        let st = await m.state
        XCTAssertEqual(st, .stopped)
    }

    func testChecksumMismatchIsNotWrittenNorAcked() async throws {
        let (a, _) = Self.item("20261219-100000-aaaaaaaa", "x.txt", "AAA")
        let t = ScriptedTransport { cmd, _, _ in
            cmd == "fetch" ? ProcessResult(status: 0, stdout: Data("BBB".utf8)) : .ok("{}")
        }
        let root = try tempDir("recv")
        let r = Receiver(root: root, helper: HelperClient(transport: t))
        do {
            _ = try await r.handle(a, machine: "devbox")
            XCTFail("expected mismatch")
        } catch SessionDropError.checksumMismatch {}
        XCTAssertFalse(t.commands().contains("ack"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("devbox").path))
    }

    func testPathComponentSanitizing() {
        XCTAssertEqual(Receiver.component("../../etc/passwd"), "_.._etc_passwd")
        XCTAssertEqual(Receiver.component(".."), "_")
        XCTAssertEqual(Receiver.component("ok-name_1.txt"), "ok-name_1.txt")
        XCTAssertEqual(Receiver.component("с интервал"), "__________")
    }

    func testIdleWatchIsDropped() async throws {
        // a watch that sends hello and then nothing (no pings) is ended after idleTimeout
        let t = ScriptedTransport(handler: { _, _, _ in ProcessResult(status: 2) }, streamer: { n in
            scriptedStream([Self.line("hello")], hold: true)
        })
        let m = MachineConnection(name: "devbox", helper: HelperClient(transport: t), receiver: nil,
                                  backoff: Backoff(jitter: 0), idleTimeout: 0.3, sleeper: { _ in })
        await m.start()
        var reasons: [String] = []
        for await ev in m.events {
            if case let .disconnected(why) = ev { reasons.append(why) }
            if reasons.count == 1 { break }
        }
        await m.stop()
        XCTAssertEqual(reasons, ["watch ended"])
    }
}
