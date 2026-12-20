import XCTest
@testable import SessionDropCore

enum Recorded {
    static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/recorded/example.jsonl")
    static func load() throws -> ReplayFixture { try ReplayFixture(contentsOf: url) }
}

final class ReplayTransportTests: SessionDropTestCase {
    func testFixtureHoldsOnlyTestSessions() throws {
        let f = try Recorded.load()
        XCTAssertFalse(f.watch.isEmpty)
        for e in f.sessionEvents { for s in e.sessions { XCTAssertTrue(s.name.hasPrefix("sessiondrop-e2e-"), s.name) } }
        for s in f.allSessionVersions { XCTAssertTrue(s.name.hasPrefix("sessiondrop-e2e-"), s.name) }
        let raw = try String(contentsOf: Recorded.url, encoding: .utf8)
        XCTAssertFalse(raw.contains("\"name\":\"webshop\""))
    }

    func testShellWordsSplitsWhatShellQuoteMakes() {
        let line = HelperLocation(path: "~/.local/bin/sessiondrop", environment: ["SESSIONDROP_HOME=/x y"])
            .commandLine(["deliver", "--text", "it's \"q\" кир", "--mode", "auto"])
        let w = ShellWords.split(line)
        XCTAssertEqual(w, ["env", "SESSIONDROP_HOME=/x y", "$HOME/.local/bin/sessiondrop", "deliver", "--text", "it's \"q\" кир", "--mode", "auto"])
        let p = ReplayTransport.parse(line)
        XCTAssertEqual(p?.cmd, "deliver")
        XCTAssertEqual(p?.args.first, "--text")
    }

    func testRunAnswersWithTheRecordedResponseOfTheSameSessionAndAction() async throws {
        let f = try Recorded.load()
        let t = ReplayTransport(fixture: f)
        let helper = HelperClient(transport: t)
        let rec = f.latestSessions.first { $0.name == "sessiondrop-e2e-rec" }!
        let bg = f.latestSessions.first { $0.name == "sessiondrop-e2e-rec-bg" }!
        let paste = try await helper.deliver(session: rec.key, action: .paste, text: "hello")
        XCTAssertEqual(paste.level, "T")
        let send = try await helper.deliver(session: rec.key, action: .send, text: "hello")
        XCTAssertEqual(send.level, "S")
        XCTAssertEqual(send.held, "no")
        let held = try await helper.deliver(session: bg.key, action: .send, text: "hello")
        XCTAssertEqual(held.held, "expected")
    }

    func testRunReplaysTheRecordedHelperError() async throws {
        let helper = HelperClient(transport: ReplayTransport(fixture: try Recorded.load()))
        do {
            _ = try await helper.deliver(session: "s_000000", text: "x")
            XCTFail("expected an error")
        } catch let SessionDropError.helper(code, _, status, _) {
            XCTAssertEqual(code, 3)
            XCTAssertEqual(status, 3)
        }
    }

    func testFetchWritesTheRecordedBytesAndTheChecksumMatches() async throws {
        let f = try Recorded.load()
        let item = f.outboxItems.first { $0.name == "report-1.txt" }!
        let dir = try tempDir("replay-fetch")
        let helper = HelperClient(transport: ReplayTransport(fixture: f))
        let out = dir.appendingPathComponent("x")
        try await helper.fetch(id: item.id, to: out)
        XCTAssertEqual(try SHA256.hex(fileAt: out).0, item.sha256)
    }

    func testStreamPlaysTheWatchLinesInOrder() async throws {
        let f = try Recorded.load()
        let helper = HelperClient(transport: ReplayTransport(fixture: f, maxGap: 0))
        let (events, cancel) = try helper.watch()
        var types: [String] = []
        for try await e in events {
            types.append(e.type)
            if types.count == f.watch.count { break }
        }
        cancel()
        XCTAssertEqual(types, f.watch.map(\.event.type))
        XCTAssertEqual(types.first, "hello")
    }
}

@MainActor
final class AppModelReplayTests: SessionDropTestCase {
    private var fixture: ReplayFixture!
    private var recvRoot: URL!
    private var suite = ""

    override func setUp() async throws {
        fixture = try Recorded.load()
        recvRoot = try tempDir("appmodel-recv")
        suite = "sessiondrop-appmodel-\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func makeModel(clipboard: any Clipboard = FakeClipboard(.text("hello from the owner")), maxGap: Double = 0) -> AppModel {
        let settings = SettingsModel.seeded(UserDefaults(suiteName: suite)!)
        let fx = fixture!, root = recvRoot!
        return AppModel(settings: settings, list: SessionListModel(), received: ReceivedModel(), clipboard: clipboard,
                        factory: { name, _ in
                            MachineBackend(name: name, transport: ReplayTransport(fixture: fx, maxGap: maxGap), bundle: nil,
                                           receiveRoot: root, ledger: nil)
                        })
    }

    private func wait(_ what: String, timeout: Double = 15, _ cond: @MainActor () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func row(_ m: AppModel, _ name: String) -> SessionRow {
        let s = fixture.allSessionVersions.first { $0.name == name }!
        return SessionRow(machine: "devbox", session: s)
    }

    func testConnectingToTheReplayFillsTheListAndReceivesTheSmallFile() async throws {
        let m = makeModel()
        m.start()
        await wait("connected") { m.list.machine("devbox")?.status == .connected }
        await wait("sessions") { m.list.machine("devbox")?.updatedAt != nil }
        // the small file is fetched, checked, written and acked through the recorded responses
        await wait("received report-1") { m.received.entries.contains { $0.name == "report-1.txt" && $0.status == .done } }
        let e = m.received.entries.first { $0.name == "report-1.txt" }!
        XCTAssertEqual(e.sessionName, "sessiondrop-e2e-rec")
        XCTAssertEqual(e.note, "sessiondrop-e2e first")
        XCTAssertTrue(FileManager.default.fileExists(atPath: e.localPath!))
        XCTAssertEqual(try SHA256.hex(fileAt: URL(fileURLWithPath: e.localPath!)).0,
                       fixture.outboxItems.first { $0.name == "report-1.txt" }!.sha256)
        // the 105 MB file is not downloaded: it waits for "Свали"
        await wait("big pending") { m.received.entries.contains { $0.name == "big.bin" } }
        XCTAssertEqual(m.received.entries.first { $0.name == "big.bin" }?.status, .pending)
        XCTAssertFalse(m.received.entries.contains { $0.name == "big.bin" && $0.status == .done })
        await m.stop()
    }

    func testPasteTextShowsTheRecordedResultInTheRow() async throws {
        let m = makeModel()
        m.start(connect: false)
        let r = row(m, "sessiondrop-e2e-rec")
        m.list.setMachines(["devbox"])
        m.list.setSessions("devbox", [r.session], at: Date())
        await m.activate(r, action: .paste)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Поставено в реда за въвеждане")
        await m.activate(r, action: .send)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Изпратено като съобщение")
    }

    func testHeldResultComesFromTheRecordedBypassSession() async throws {
        let m = makeModel()
        m.start(connect: false)
        let r = row(m, "sessiondrop-e2e-rec-b")
        await m.activate(r, action: .send)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Изпратено, чака одобрение в терминала")
        XCTAssertEqual(m.feedback(for: r.id)?.tone, .orange)
        m.tick(now: Date().addingTimeInterval(9))
        XCTAssertNotNil(m.feedback(for: r.id))
        m.tick(now: Date().addingTimeInterval(11))
        XCTAssertNil(m.feedback(for: r.id))
    }

    func testSuccessClearsAfterFourSecondsAndOnClose() async throws {
        let m = makeModel()
        m.start(connect: false)
        let r = row(m, "sessiondrop-e2e-rec")
        await m.activate(r, action: .paste)
        XCTAssertNotNil(m.feedback(for: r.id))
        m.tick(now: Date().addingTimeInterval(3))
        XCTAssertNotNil(m.feedback(for: r.id))
        m.tick(now: Date().addingTimeInterval(5))
        XCTAssertNil(m.feedback(for: r.id))
        await m.activate(r, action: .paste)
        m.popoverDidClose()
        XCTAssertNil(m.feedback(for: r.id))
    }

    func testErrorStaysUntilNextActionAndSurvivesClose() async throws {
        let m = makeModel()
        m.start(connect: false)
        let gone = SessionRow(machine: "devbox", session: Session(key: "s_000000", name: "gone"))
        await m.activate(gone, action: .paste)
        XCTAssertEqual(m.feedback(for: gone.id)?.text, "Грешка: Сесията вече я няма")
        XCTAssertTrue(m.feedback(for: gone.id)!.canRetry)
        m.tick(now: Date().addingTimeInterval(3600))
        m.popoverDidClose()
        XCTAssertNotNil(m.feedback(for: gone.id))
        await m.retryLast(gone)
        XCTAssertEqual(m.feedback(for: gone.id)?.text, "Грешка: Сесията вече я няма")
    }

    func testEmptyClipboardIsAResultInTheRow() async throws {
        let m = makeModel(clipboard: FakeClipboard(.empty))
        m.start(connect: false)
        let r = row(m, "sessiondrop-e2e-rec")
        await m.activate(r, action: .paste)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Clipboard-ът е празен")
    }

    func testDropOnRowUsesTheDefaultActionAndOptionTurnsItAround() async throws {
        let m = makeModel(clipboard: FakeClipboard(.empty))
        m.start(connect: false)
        let r = row(m, "sessiondrop-e2e-rec")
        await m.drop([.text("dropped")], on: r, optionHeld: false)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Поставено в реда за въвеждане")
        await m.drop([.text("dropped")], on: r, optionHeld: true)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Изпратено като съобщение")
        m.settings.dropAction = .send
        await m.drop([.text("dropped")], on: r, optionHeld: false)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Изпратено като съобщение")
    }

    func testFolderDropOnARowUploadsNothing() async throws {
        let m = makeModel(clipboard: FakeClipboard(.empty))
        m.start(connect: false)
        let r = row(m, "sessiondrop-e2e-rec")
        await m.drop([.fileURL(try tempDir("folder"))], on: r, optionHeld: false)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Папки не се поддържат")
    }

    func testDropOnTheIconKeepsContentPendingUntilARowIsChosen() async throws {
        let clip = FakeClipboard(.text("clipboard text"))
        let m = makeModel(clipboard: clip)
        m.start(connect: false)
        let r = row(m, "sessiondrop-e2e-rec")
        XCTAssertNil(m.drop([.text("pending text")]))
        XCTAssertEqual(m.pending, .text("pending text"))
        XCTAssertEqual(m.pending?.barText, "Текст: избери сесия")
        await m.activate(r, action: .paste)
        XCTAssertNil(m.pending)
        XCTAssertEqual(m.feedback(for: r.id)?.text, "Поставено в реда за въвеждане")
        XCTAssertEqual(clip.writes, [])  // short text: nothing uploaded, the clipboard is untouched
    }

    func testIconDropOfAFolderIsRejected() throws {
        let m = makeModel()
        XCTAssertEqual(m.drop([.fileURL(try tempDir("folder2"))]), .folder)
        XCTAssertNil(m.pending)
    }

    func testEscapeOrder() {
        let m = makeModel()
        m.noteRowID = "x"
        m.list.query = "q"
        _ = m.drop([.text("t")])
        XCTAssertEqual(m.escape(), .closedNoteField)
        XCTAssertEqual(m.escape(), .clearedSearch)
        XCTAssertEqual(m.escape(), .cancelledPending)
        XCTAssertEqual(m.escape(), .closePopover)
    }

    func testOpeningFromADragShowsSessionsAndCloseCancelsPending() {
        let m = makeModel()
        m.selectTab(.received)
        _ = m.drop([.text("t")])
        XCTAssertEqual(m.tab, .sessions)
        m.popoverDidOpen(fromDrag: true)
        XCTAssertEqual(m.tab, .sessions)
        m.popoverDidClose()
        XCTAssertNil(m.pending)
    }

    func testEnterAndShortcutsGoThroughTheSelectedRows() async throws {
        let m = makeModel()
        m.start(connect: false)
        let a = row(m, "sessiondrop-e2e-rec"), b = row(m, "sessiondrop-e2e-rec-b")
        m.list.setMachines(["devbox"])
        m.list.update("devbox") { $0.status = .connected }
        m.list.setSessions("devbox", [a.session, b.session], at: Date())
        m.list.usage.touch("devbox", a.session.key, at: Date())
        let first = m.list.firstResult!
        await m.enter(option: false)
        XCTAssertEqual(m.feedback(for: first.id)?.text, "Поставено в реда за въвеждане")
        let second = m.list.row(shortcut: 2)!
        await m.shortcut(2, option: true)
        XCTAssertNotNil(m.feedback(for: second.id))
    }

    func testOfflineMachineAfterAFailedConnection() async throws {
        let settings = SettingsModel.seeded(UserDefaults(suiteName: suite)!)
        let root = recvRoot!
        let m = AppModel(settings: settings, list: SessionListModel(), received: ReceivedModel(), clipboard: FakeClipboard(),
                         factory: { name, _ in
                             MachineBackend(name: name, transport: DownTransport(), bundle: nil, receiveRoot: root, ledger: nil)
                         })
        m.start()
        await wait("offline") {
            if case .offline = m.list.machine("devbox")?.status { return true }
            return false
        }
        let g = m.list.groups[0]
        XCTAssertEqual(g.message, "Няма връзка: Връзката изтече")
        XCTAssertTrue(g.showRetry)
        await m.stop()
    }
}

struct DownTransport: Transport {
    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        throw SessionDropError.connection("ssh: connect to host devbox port 22: Connection timed out")
    }

    func stream(_ commandLine: String) throws -> LineStream {
        throw SessionDropError.connection("ssh: connect to host devbox port 22: Connection timed out")
    }
}
