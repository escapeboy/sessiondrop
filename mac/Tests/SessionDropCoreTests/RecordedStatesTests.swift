import XCTest
@testable import SessionDropCore

/// The states the screenshot review asked for, each from a recorded helper response.
@MainActor
final class RecordedStatesTests: SessionDropTestCase {
    private var fixture: ReplayFixture!
    private var suite = ""

    override func setUp() async throws {
        fixture = try Recorded.load()
        suite = "sessiondrop-recorded-\(UUID().uuidString)"
    }

    override func tearDown() async throws { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

    private func model(clipboard: ClipboardContent = .empty) -> AppModel {
        let fx = fixture!
        let root = FileManager.default.temporaryDirectory
        let m = AppModel(settings: SettingsModel.seeded(UserDefaults(suiteName: suite)!), list: SessionListModel(),
                         received: ReceivedModel(), clipboard: FakeClipboard(clipboard), factory: { name, _ in
                             MachineBackend(name: name, transport: ReplayTransport(fixture: fx, maxGap: 0), bundle: nil,
                                            receiveRoot: root, ledger: nil)
                         })
        m.start(connect: false)
        return m
    }

    private func row(_ name: String, state: String? = nil) throws -> SessionRow {
        let s = try XCTUnwrap(fixture.allSessionVersions.first { $0.name == name && (state == nil || $0.state == state) })
        return SessionRow(machine: "devbox", session: s)
    }

    private func file(_ label: String) throws -> URL {
        let c = try XCTUnwrap(fixture.call(labelled: label))
        let d = try tempDir("rec")
        let i = try XCTUnwrap(c.args.firstIndex(of: "--name"))
        let u = d.appendingPathComponent(c.args[i + 1])
        try XCTUnwrap(c.input).write(to: u)
        return u
    }

    func testRecordedSessionsHaveTheStatesTheScreensNeed() throws {
        let all = fixture.allSessionVersions
        for (name, state) in [("sessiondrop-e2e-rec", "idle"), ("sessiondrop-e2e-busy", "busy"), ("sessiondrop-e2e-wait", "waiting"),
                              ("sessiondrop-e2e-rec-b", "idle"), ("sessiondrop-e2e-rec-bg", "unknown"), ("sessiondrop-e2e-bg-u", "busy")] {
            XCTAssertTrue(all.contains { $0.name == name && $0.state == state }, "\(name) \(state)")
        }
        XCTAssertEqual(all.first { $0.name == "sessiondrop-e2e-bg-u" }?.inbound, "unknown")
        XCTAssertEqual(all.first { $0.name == "sessiondrop-e2e-bg-c" }?.deliver, [])
        // all of them have their own key
        XCTAssertEqual(Set(all.filter { $0.state == "idle" || $0.state == "waiting" }.map(\.key)).count,
                       Set(all.filter { $0.state == "idle" || $0.state == "waiting" }.map(\.name)).count)
    }

    func testHeldUnknownFromTheRecordedUnknownClassSession() async throws {
        let m = model(clipboard: .text("hello"))
        let r = try row("sessiondrop-e2e-bg-u", state: "busy")
        await m.activate(r, action: .send)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Изпратено; може да чака одобрение")
        XCTAssertEqual(r.plan(.send).text, "→ като съобщение · може да чака одобрение")
    }

    func testLevelCFromASessionWithoutDeliveryLevels() async throws {
        let m = model()
        let r = try row("sessiondrop-e2e-bg-c")
        XCTAssertEqual(r.plan(.paste).text, "→ само clipboard")
        await m.drop([.fileURL(try file("x-recv"))], on: r, optionHeld: false)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Качено, пътят е в clipboard-а")
    }

    func testPartialUploadFromARealHelperError() async throws {
        let m = model()
        let r = try row("sessiondrop-e2e-rec", state: "idle")
        await m.drop([.fileURL(try file("a-recv")), .fileURL(try file("a-recv-bad"))], on: r, optionHeld: false)
        let f = try XCTUnwrap(m.feedback(for: r.id))
        XCTAssertEqual(f.text, "Качени 1 от 2. Грешка при запис на машината")
        XCTAssertEqual(f.tone, .red)
    }

    func testReceivedErrorFromARealFetchFailure() async throws {
        let m = model()
        let big = try XCTUnwrap(fixture.outboxItems.first { $0.name == "big.bin" })
        m.received.announcePending(big, machine: "devbox")
        await m.download(ReceivedEntry.key("devbox", big.id))
        guard case let .failed(why)? = m.received.entry(ReceivedEntry.key("devbox", big.id))?.status else {
            return XCTFail("expected a failure")
        }
        XCTAssertFalse(why.isEmpty)
    }

    func testTwoUnseenItemsGiveTheBadge() throws {
        let m = model()
        for i in fixture.outboxItems.filter({ $0.name == "big.bin" || $0.name == "notes.md" }) {
            m.received.announcePending(i, machine: "devbox")
        }
        XCTAssertEqual(m.received.tabTitle, "Получени (2)")
    }

    func testTheRecordedSshFailureIsTheRealText() throws {
        let c = try XCTUnwrap(fixture.call(labelled: "ssh-unreachable"))
        XCTAssertEqual(c.status, 255)
        XCTAssertTrue(c.stderr.contains("Could not resolve hostname sessiondrop-no-such-host"))
        XCTAssertEqual(ErrorReason.translate(c.stderr), "Хостът не е намерен")
    }
}
