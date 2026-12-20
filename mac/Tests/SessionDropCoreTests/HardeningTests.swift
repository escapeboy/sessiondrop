import XCTest
@testable import SessionDropCore

/// Records every call and what the folder looked like at that moment; can be told to fail.
final class FakeQuarantine: QuarantineApplying, @unchecked Sendable {
    struct Call { var path: String; var existed: Bool; var inFinalPlace: Bool }
    private let lock = NSLock()
    private var _calls: [Call] = []
    var fail = false
    let finalDir: @Sendable () -> URL?

    init(finalDir: @escaping @Sendable () -> URL? = { nil }) { self.finalDir = finalDir }

    var calls: [Call] { lock.withLock { _calls } }

    func apply(to url: URL) throws {
        let fm = FileManager.default
        var inFinal = false
        if let d = finalDir(), let names = try? fm.subpathsOfDirectory(atPath: d.path) {
            inFinal = names.contains { !$0.contains(".partial-") && $0.hasSuffix("f.bin") }
        }
        lock.withLock { _calls.append(Call(path: url.path, existed: fm.fileExists(atPath: url.path), inFinalPlace: inFinal)) }
        if fail { throw SessionDropError.local("fake quarantine refused") }
    }
}

private func outboxItem(_ id: String, data: Data) throws -> OutboxItem {
    let f = try tempDir("sha").appendingPathComponent("x")
    try data.write(to: f)
    return OutboxItem(id: id, session: "s1", sessionName: "webshop", machine: "devbox", name: "f.bin", size: Int64(data.count),
                      sha256: try SHA256.hex(fileAt: f).0, createdAt: "2026-12-19T14:00:00Z")
}

final class QuarantineBeforePlacementTests: SessionDropTestCase {
    func testQuarantineIsAppliedToThePartialFileBeforeItIsLinkedIntoItsPlace() async throws {
        let data = Data("payload".utf8)
        let root = try tempDir("q")
        let q = FakeQuarantine(finalDir: { root })
        let r = Receiver(root: root, helper: HelperClient(transport: FetchStubTransport(bytes: data)), quarantine: q)
        let f = try await r.handle(try outboxItem("a", data: data), machine: "devbox")
        XCTAssertEqual(q.calls.count, 1)
        let c = try XCTUnwrap(q.calls.first)
        XCTAssertTrue(c.existed)
        XCTAssertTrue(c.path.contains(".partial-"), "the partial file, not the final one: \(c.path)")
        XCTAssertFalse(c.inFinalPlace, "the final name did not exist yet")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        XCTAssertNil(f.quarantineError)
    }

    func testAFailureToSetItIsReportedOnTheFileAndTheFileIsStillThere() async throws {
        let data = Data("payload".utf8)
        let root = try tempDir("q")
        let q = FakeQuarantine()
        q.fail = true
        let r = Receiver(root: root, helper: HelperClient(transport: FetchStubTransport(bytes: data)), quarantine: q)
        let f = try await r.handle(try outboxItem("a", data: data), machine: "devbox")
        XCTAssertTrue(try XCTUnwrap(f.quarantineError).contains("fake quarantine refused"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
    }

    func testNoQuarantineIsAppliedToAFileThatFailedItsChecksum() async throws {
        let root = try tempDir("q")
        let q = FakeQuarantine()
        let r = Receiver(root: root, helper: HelperClient(transport: FetchStubTransport(bytes: Data("other".utf8))), quarantine: q)
        var item = try outboxItem("a", data: Data("payload".utf8))
        item.size = 5
        do { _ = try await r.handle(item, machine: "devbox"); XCTFail("expected a checksum error") } catch {}
        XCTAssertEqual(q.calls.count, 0)
    }

    @MainActor
    func testTheWarningReachesTheReceivedList() {
        let m = ReceivedModel()
        var f = ReceivedFile(id: "a", path: "/dl/a", size: 1, sha256: "x", machine: "devbox", session: "s", name: "a.txt",
                             note: nil, duplicate: false)
        f.quarantineError = "errno 1"
        m.didReceive(f)
        XCTAssertNotNil(m.entries.first?.warning)
        XCTAssertTrue(m.entries.first?.warning?.contains("errno 1") == true)
        let clean = ReceivedFile(id: "b", path: "/dl/b", size: 1, sha256: "x", machine: "devbox", session: "s", name: "b.txt",
                                 note: nil, duplicate: false)
        m.didReceive(clean)
        XCTAssertNil(m.entry("devbox/b")?.warning)
    }

    func testBackendPassesItsQuarantineToTheReceiverOnAManualDownload() async throws {
        let data = Data("payload".utf8)
        let q = FakeQuarantine()
        let b = MachineBackend(name: "devbox", transport: FetchStubTransport(bytes: data), bundle: nil,
                               receiveRoot: try tempDir("qb"), ledger: nil, quarantine: q)
        _ = try await b.download(try outboxItem("a", data: data))
        XCTAssertEqual(q.calls.count, 1)
    }
}

final class DownloadBudgetTests: SessionDropTestCase {
    func testTheConstantsAre200ItemsAnd2GBPerDay() {
        XCTAssertEqual(DownloadBudget.dailyItemLimit, 200)
        XCTAssertEqual(DownloadBudget.dailyByteLimit, 2_000_000_000)
    }

    func testItemCountLimit() {
        let b = DownloadBudget()
        for i in 0..<200 { XCTAssertTrue(b.admit(id: "i\(i)", size: 1), "\(i)") }
        XCTAssertFalse(b.admit(id: "i200", size: 1))
        XCTAssertTrue(b.admit(id: "i5", size: 1), "an id admitted today is admitted again for free")
    }

    func testByteLimit() {
        let b = DownloadBudget()
        XCTAssertTrue(b.admit(id: "a", size: 99_000_000))
        for i in 0..<19 { XCTAssertTrue(b.admit(id: "b\(i)", size: 99_000_000)) }   // 20 x 99 MB = 1.98 GB
        XCTAssertFalse(b.admit(id: "c", size: 30_000_000))
        XCTAssertTrue(b.admit(id: "d", size: 20_000_000))
    }

    func testANewDayStartsAgain() {
        let day = LockedBox(Date(timeIntervalSince1970: 1_800_000_000))
        let b = DownloadBudget(maxItems: 1, clock: { day.get() })
        XCTAssertTrue(b.admit(id: "a", size: 1))
        XCTAssertFalse(b.admit(id: "b", size: 1))
        day.set(day.get().addingTimeInterval(2 * 86400))
        XCTAssertTrue(b.admit(id: "b", size: 1))
    }

    func testTheCountSurvivesARestart() throws {
        let f = try tempDir("budget").appendingPathComponent("b.json")
        let first = DownloadBudget(file: f, maxItems: 1)
        XCTAssertTrue(first.admit(id: "a", size: 1))
        XCTAssertFalse(DownloadBudget(file: f, maxItems: 1).admit(id: "b", size: 1))
    }

    private static func outbox(_ id: String, _ size: Int) -> String {
        let it = #"{"id":"\#(id)","session":"s","sessionName":"n","machine":"devbox","name":"a","size":\#(size),"sha256":"00","createdAt":"t","acked":false}"#
        return #"{"v":1,"type":"outbox","items":[\#(it)],"time":"t"}"#
    }

    func testItemsBeyondTheBudgetWaitForAClickLikeLargeOnes() async throws {
        let lines = ["a", "b", "c"].map { Self.outbox($0, 10) }
        let base = ScriptedTransport(handler: { _, _, _ in ProcessResult(status: 0) }, streamer: { _ in scriptedStream(lines) })
        let waiting = LockedBox<[String]>([])
        let gate = GatedTransport(base: base, limit: 100, machine: "devbox", registry: ItemRegistry(),
                                  onLarge: { waiting.set(waiting.get() + $0.map(\.id)) },
                                  budget: DownloadBudget(maxItems: 2))
        var passed: [String] = []
        for try await l in try gate.stream("sessiondrop watch").lines {
            passed += try JSONDecoder().decode(Event.self, from: Data(l.utf8)).items.map(\.id)
        }
        XCTAssertEqual(passed, ["a", "b"])
        XCTAssertEqual(waiting.get(), ["c"])
    }
}

@MainActor
final class LegacyMigrationTests: SessionDropTestCase {
    private var suites: [String] = []

    private func defaults() -> UserDefaults {
        let s = "sessiondrop-mig-\(UUID().uuidString)"
        suites.append(s)
        return UserDefaults(suiteName: s)!
    }

    override func tearDown() async throws {
        for s in suites { UserDefaults(suiteName: s)?.removePersistentDomain(forName: s) }
    }

    private let old: [String: Any] = [
        "settings.machines": ["devbox"], "settings.launchAtLogin": true, "settings.dropAction": "send",
        "usage.devbox/s_1": 3, "NSWindow Frame x": "1 2 3 4", "other": 1,
    ]

    private func run(_ d: UserDefaults, _ values: [String: Any]?, support: (URL, URL)? = nil,
                     login: @escaping () throws -> Void = {}) throws -> LegacyMigration.Result {
        let base = try tempDir("mig")
        return LegacyMigration.run(defaults: d, oldValues: values,
                                   oldSupport: support?.0 ?? base.appendingPathComponent("old"),
                                   newSupport: support?.1 ?? base.appendingPathComponent("new"), enableLoginItem: login)
    }

    /// A start that crashed after the first key: the next start copies the rest.
    func testAnInterruptedMigrationIsFinishedOnTheNextStart() throws {
        let d = defaults()
        d.set(true, forKey: LegacyMigration.startedKey)
        d.set("send", forKey: "settings.dropAction")
        let r = try run(d, old)
        XCTAssertEqual(d.stringArray(forKey: "settings.machines"), ["devbox"])
        XCTAssertEqual(d.integer(forKey: "usage.devbox/s_1"), 3)
        XCTAssertFalse(r.copiedKeys.isEmpty)
        XCTAssertNotNil(d.object(forKey: LegacyMigration.markerKey))
        XCTAssertNil(d.object(forKey: LegacyMigration.startedKey))
        // and once finished it never runs again
        XCTAssertEqual(try run(d, old).copiedKeys, [])
    }

    /// A folder left by a crashed copy does not block the next attempt.
    func testALeftoverStagingFolderIsReplaced() throws {
        let base = try tempDir("mig2")
        let oldDir = base.appendingPathComponent("Old"), newDir = base.appendingPathComponent("SessionDrop")
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: oldDir.appendingPathComponent("received-history.json"))
        let staging = base.appendingPathComponent(".SessionDrop.migrating")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: staging.appendingPathComponent("partial"))
        let r = try run(defaults(), nil, support: (oldDir, newDir))
        XCTAssertTrue(r.copiedSupportFiles)
        XCTAssertTrue(FileManager.default.fileExists(atPath: newDir.appendingPathComponent("received-history.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: newDir.appendingPathComponent("partial").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testSettingsAndUsageKeysAreCopiedAndNothingElse() throws {
        let d = defaults()
        let r = try run(d, old)
        XCTAssertEqual(r.copiedKeys, ["settings.dropAction", "settings.launchAtLogin", "settings.machines", "usage.devbox/s_1"])
        XCTAssertEqual(d.stringArray(forKey: "settings.machines"), ["devbox"])
        XCTAssertEqual(d.string(forKey: "settings.dropAction"), "send")
        XCTAssertEqual(d.integer(forKey: "usage.devbox/s_1"), 3)
        XCTAssertNil(d.object(forKey: "other"))
        XCTAssertNil(d.object(forKey: "NSWindow Frame x"))
        let stamp = try XCTUnwrap(d.string(forKey: LegacyMigration.markerKey))
        XCTAssertNotNil(ISO8601DateFormatter().date(from: stamp))
        XCTAssertEqual(SettingsModel(defaults: d).machines, ["devbox"])
    }

    func testItRunsOnlyOnce() throws {
        let d = defaults()
        _ = try run(d, old)
        d.set(["other-box"], forKey: "settings.machines")
        let again = try run(d, old)
        XCTAssertEqual(again.copiedKeys, [])
        XCTAssertEqual(d.stringArray(forKey: "settings.machines"), ["other-box"])
    }

    func testNewDefaultsThatAlreadyHoldSettingsAreNotTouched() throws {
        let d = defaults()
        d.set("paste", forKey: "settings.dropAction")
        let r = try run(d, old)
        XCTAssertEqual(r.copiedKeys, [])
        XCTAssertNil(d.object(forKey: LegacyMigration.markerKey))
        XCTAssertNil(d.stringArray(forKey: "settings.machines"))
    }

    func testNothingToCopyWhenTheOldDomainHasNoSettings() throws {
        let d = defaults()
        XCTAssertEqual(try run(d, nil).copiedKeys, [])
        XCTAssertEqual(try run(d, ["other": 1]).copiedKeys, [])
        XCTAssertNil(d.object(forKey: LegacyMigration.markerKey))
    }

    func testTheLegacyDefaultMachineStillWorksAfterTheCopy() throws {
        // the old app never saved its machine list: no settings.machines key, but other settings
        let d = defaults()
        _ = try run(d, ["settings.dropAction": "paste"])
        XCTAssertEqual(SettingsModel(defaults: d).machines, SettingsModel.legacyDefaultMachines)
        XCTAssertEqual(d.stringArray(forKey: "settings.machines"), SettingsModel.legacyDefaultMachines)
    }

    func testLaunchAtLoginRegistersTheNewAppOnlyWhenItWasOn() throws {
        let calls = LockedBox(0)
        var r = try run(defaults(), old, login: { calls.set(calls.get() + 1) })
        XCTAssertTrue(r.launchAtLogin)
        XCTAssertEqual(calls.get(), 1)
        r = try run(defaults(), ["settings.launchAtLogin": false, "settings.dropAction": "send"], login: { calls.set(calls.get() + 1) })
        XCTAssertFalse(r.launchAtLogin)
        XCTAssertEqual(calls.get(), 1)
    }

    func testALoginItemFailureIsReportedAndDoesNotStopTheCopy() throws {
        struct Refused: Error {}
        let d = defaults()
        let r = try run(d, old, login: { throw Refused() })
        XCTAssertNotNil(r.loginItemError)
        XCTAssertEqual(d.stringArray(forKey: "settings.machines"), ["devbox"])
    }

    func testSupportFilesAreCopiedWhenTheNewFolderDoesNotExist() throws {
        let base = try tempDir("mig-files")
        let oldDir = base.appendingPathComponent("OldName"), newDir = base.appendingPathComponent("NewName")
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try Data("[1]".utf8).write(to: oldDir.appendingPathComponent("received-history.json"))
        try Data("[2]".utf8).write(to: oldDir.appendingPathComponent("received-devbox.json"))
        let r = try run(defaults(), nil, support: (oldDir, newDir))
        XCTAssertTrue(r.copiedSupportFiles)
        XCTAssertEqual(try Data(contentsOf: newDir.appendingPathComponent("received-devbox.json")), Data("[2]".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldDir.appendingPathComponent("received-history.json").path),
                      "the old files stay")
    }

    func testAnExistingNewFolderIsLeftAlone() throws {
        let base = try tempDir("mig-files")
        let oldDir = base.appendingPathComponent("OldName"), newDir = base.appendingPathComponent("NewName")
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: oldDir.appendingPathComponent("x.json"))
        let r = try run(defaults(), nil, support: (oldDir, newDir))
        XCTAssertFalse(r.copiedSupportFiles)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newDir.appendingPathComponent("x.json").path))
    }
}
