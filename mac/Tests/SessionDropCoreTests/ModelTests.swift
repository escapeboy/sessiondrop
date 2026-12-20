import Foundation
import XCTest
@testable import SessionDropCore

final class ModelTests: SessionDropTestCase {
    func testVersionFromRealHelper() throws {
        let v = try JSONDecoder().decode(HelperVersion.self, from: Fixture.data("version.json"))
        XCTAssertEqual(v.helper, "dev")
        XCTAssertEqual(v.protocol, 1)
        XCTAssertNotNil(v.adapter)
    }

    func testSessionsFromRealHelper() throws {
        let env = try JSONDecoder().decode(SessionsEnvelope.self, from: Fixture.data("sessions.json"))
        let ss = try XCTUnwrap(env.sessions)
        XCTAssertEqual(ss.count, 2)
        let withPane = try XCTUnwrap(ss.first { $0.tmux != nil })
        XCTAssertTrue(withPane.key.hasPrefix("s_"))
        XCTAssertTrue(withPane.tmux!.pane.hasPrefix("%"))
        XCTAssertTrue(withPane.deliver.contains("tmux"))
        let remote = try XCTUnwrap(ss.first { $0.tmux == nil })
        XCTAssertTrue(remote.remote)
        XCTAssertEqual(remote.deliver, ["socket"])
    }

    func testUnknownFieldsIgnoredAndMissingDefaulted() throws {
        let json = #"{"key":"s_1","name":"x","future":{"a":1},"pid":5}"#
        let s = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        XCTAssertEqual(s.key, "s_1")
        XCTAssertEqual(s.state, "unknown")
        XCTAssertEqual(s.deliver, [])
        XCTAssertNil(s.tmux)
        XCTAssertFalse(s.remote)
    }

    func testWatchEventsFromRealHelper() throws {
        let lines = try String(decoding: Fixture.data("watch.jsonl"), as: UTF8.self).split(separator: "\n")
        let events = try lines.map { try JSONDecoder().decode(Event.self, from: Data($0.utf8)) }
        XCTAssertEqual(events.map(\.type), ["hello", "sessions", "outbox", "ping"])
        XCTAssertEqual(events[0].machine, "devbox")
        XCTAssertEqual(events[1].sessions, []) // "sessions": [] is an empty list
        XCTAssertEqual(events[3].sessions, []) // missing "sessions" is an empty list too
        let item = try XCTUnwrap(events[2].items.first)
        XCTAssertEqual(item.id, "20261219-134248-c0ce7ab2")
        XCTAssertEqual(item.size, 8)
        XCTAssertEqual(item.note, "a note")
        XCTAssertFalse(item.acked)
    }

    func testSendResult() throws {
        let r = try JSONDecoder().decode(SendResult.self, from: Fixture.data("send.json"))
        XCTAssertEqual(r.status, "queued")
        XCTAssertEqual(r.items.count, 1)
    }

    func testHelperErrorWithPartialDeliverResult() async throws {
        let body = try String(decoding: Fixture.data("deliver-guard.json"), as: UTF8.self)
        let t = ScriptedTransport { _, _, _ in ProcessResult(status: 4, stdout: Data(body.utf8)) }
        let c = HelperClient(transport: t)
        do {
            _ = try await c.deliver(session: "s_1", text: "x")
            XCTFail("expected an error")
        } catch let SessionDropError.helper(code, message, status, partial) {
            XCTAssertEqual(code, 4)
            XCTAssertEqual(status, 4)
            XCTAssertTrue(message.contains("not a test session"))
            XCTAssertEqual(partial?.level, "C")
            XCTAssertEqual(partial?.reason, "guard")
        }
    }

    func testHelperErrorNoSession() async throws {
        let body = try String(decoding: Fixture.data("recv-nosession.json"), as: UTF8.self)
        let t = ScriptedTransport { _, _, _ in ProcessResult(status: 3, stdout: Data(body.utf8)) }
        do {
            _ = try await HelperClient(transport: t).sessions()
            XCTFail("expected an error")
        } catch let e as SessionDropError {
            XCTAssertEqual(e.exitCode, 3)
        }
    }

    func testMissingHelperIsExit127() async throws {
        let t = ScriptedTransport { _, _, _ in ProcessResult(status: 127, stderr: "sh: 1: /x/sessiondrop: not found") }
        do {
            _ = try await HelperClient(transport: t).version()
            XCTFail("expected an error")
        } catch let SessionDropError.helperMissing(m) {
            XCTAssertTrue(m.contains("not found"))
        }
    }
}
