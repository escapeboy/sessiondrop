import XCTest
@testable import SessionDropCore

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ t: Date) { self.t = t }
    var now: Date {
        get { lock.withLock { t } }
        set { lock.withLock { t = newValue } }
    }
}

final class DropTests: SessionDropTestCase {
    private func dir() throws -> URL { try tempDir("drop") }

    func testFilesAreAccepted() throws {
        let d = try dir()
        let f = d.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: f)
        guard case let .success(c) = DropClassifier.classify([.fileURL(f)]) else { return XCTFail() }
        XCTAssertEqual(c, .files([f]))
        XCTAssertEqual(c.barText, "1 файл: избери сесия")
    }

    func testFolderRejectsTheWholeDrop() throws {
        let d = try dir()
        let f = d.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: f)
        guard case let .failure(r) = DropClassifier.classify([.fileURL(f), .fileURL(d)]) else { return XCTFail() }
        XCTAssertEqual(r, .folder)
        XCTAssertEqual(r.feedback.text, "Папки не се поддържат")
    }

    func testFilesWithTextAreMixed() throws {
        let d = try dir()
        let f = d.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: f)
        guard case let .failure(r) = DropClassifier.classify([.fileURL(f), .text("hi")]) else { return XCTFail() }
        XCTAssertEqual(r, .mixed)
        XCTAssertEqual(r.feedback.text, "Грешка: смесено съдържание")
    }

    func testImageAndTextAndEmpty() {
        guard case let .success(i) = DropClassifier.classify([.image(Data([1, 2]))]) else { return XCTFail() }
        XCTAssertEqual(i.barText, "1 изображение: избери сесия")
        guard case let .success(t) = DropClassifier.classify([.text("a"), .text("b")]) else { return XCTFail() }
        XCTAssertEqual(t, .text("a\nb"))
        XCTAssertEqual(t.barText, "Текст: избери сесия")
        guard case let .failure(e) = DropClassifier.classify([]) else { return XCTFail() }
        XCTAssertEqual(e, .empty)
    }

    func testPluralBarText() {
        let urls = (1...3).map { URL(fileURLWithPath: "/x/\($0)") }
        XCTAssertEqual(PendingContent.files(urls).barText, "3 файла: избери сесия")
    }
}

@MainActor
final class ReceivedModelTests: SessionDropTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func file(_ id: String, session: String = "webshop", machine: String = "devbox", size: Int64 = 10,
                      dup: Bool = false) -> ReceivedFile {
        ReceivedFile(id: id, path: "/dl/\(id)", size: size, sha256: "x", machine: machine, session: session, name: "\(id).txt",
                     note: nil, duplicate: dup)
    }

    func testAutoDownloadLimitIs100MB() {
        XCTAssertTrue(ReceivedModel.shouldAutoDownload(size: 0))
        XCTAssertTrue(ReceivedModel.shouldAutoDownload(size: 100_000_000))
        XCTAssertFalse(ReceivedModel.shouldAutoDownload(size: 100_000_001))
    }

    func testGroupsPerSessionNewestFirstAndBadge() {
        let c = TestClock(t0)
        let m = ReceivedModel(clock: { c.now })
        m.didReceive(file("a1", session: "webshop"))
        c.now = t0.addingTimeInterval(10)
        m.didReceive(file("b1", session: "sessiondrop"))
        c.now = t0.addingTimeInterval(20)
        m.didReceive(file("a2", session: "webshop"))
        XCTAssertEqual(m.groups.map(\.title), ["webshop · devbox", "sessiondrop · devbox"])
        XCTAssertEqual(m.groups[0].entries.map(\.itemID), ["a2", "a1"])
        XCTAssertEqual(m.tabTitle, "Получени (3)")
        m.markAllSeen()
        XCTAssertEqual(m.tabTitle, "Получени")
        XCTAssertEqual(m.unseenCount, 0)
    }

    func testRepeatedIdIsNotShownTwice() {
        let m = ReceivedModel(clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        m.didReceive(file("a1"))
        m.didReceive(file("a1", dup: true))
        XCTAssertEqual(m.entries.count, 1)
    }

    func testLargeItemWaitsThenBecomesDone() {
        let m = ReceivedModel(clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        let item = OutboxItem(id: "big", session: "s1", sessionName: "webshop", machine: "devbox", name: "big.bin",
                              size: 240_000_000, sha256: "x", note: "n", createdAt: "2026-12-19T14:43:43Z")
        m.announcePending(item, machine: "devbox")
        m.announcePending(item, machine: "devbox")
        XCTAssertEqual(m.entries.count, 1)
        XCTAssertEqual(m.entry("devbox/big")?.status, .pending)
        XCTAssertFalse(m.entry("devbox/big")!.canDragOut)
        m.startDownload("devbox/big")
        XCTAssertEqual(m.entry("devbox/big")?.status, .downloading)
        m.fail("devbox/big", "Връзката изтече")
        XCTAssertEqual(m.entry("devbox/big")?.status, .failed("Връзката изтече"))
        m.didReceive(file("big", size: 240_000_000))
        XCTAssertEqual(m.entry("devbox/big")?.status, .done)
        XCTAssertTrue(m.entry("devbox/big")!.canDragOut)
        XCTAssertEqual(m.entries.count, 1)
    }

    func testHistoryPersistsAndOldItemsAreDropped() throws {
        let url = try tempDir("recv").appendingPathComponent("received.json")
        let c = TestClock(t0)
        let m = ReceivedModel(store: FileReceivedStore(url: url), clock: { c.now })
        m.didReceive(file("old"))
        c.now = t0.addingTimeInterval(10 * 86400)
        m.didReceive(file("new"))
        let again = ReceivedModel(store: FileReceivedStore(url: url), clock: { c.now })
        XCTAssertEqual(Set(again.entries.map(\.itemID)), ["old", "new"])
        c.now = t0.addingTimeInterval(15 * 86400)
        let later = ReceivedModel(store: FileReceivedStore(url: url), clock: { c.now })
        XCTAssertEqual(later.entries.map(\.itemID), ["new"])
    }

    func testEmptyList() {
        XCTAssertTrue(ReceivedModel().isEmpty)
    }

    func testNoticeTextsSingleAndGrouped() {
        var one = file("a", size: 412_000)
        one.note = "готово"
        let n = ReceivedNotice.make([one], session: "webshop")
        XCTAssertEqual(n.title, "Получен файл от webshop")
        XCTAssertEqual(n.body, "a.txt (412 KB)\nготово")
        let g = ReceivedNotice.make([file("a"), file("b"), file("c")], session: "webshop")
        XCTAssertEqual(g.title, "Получени 3 файла от webshop")
        XCTAssertEqual(g.files.count, 3)
    }

    func testBatcherGroupsFilesWithinFiveSeconds() {
        let b = NoticeBatcher()
        b.add(file("a"), at: t0)
        b.add(file("b"), at: t0.addingTimeInterval(2))
        XCTAssertTrue(b.due(at: t0.addingTimeInterval(4)).isEmpty)
        let due = b.due(at: t0.addingTimeInterval(5))
        XCTAssertEqual(due.count, 1)
        XCTAssertEqual(due[0].title, "Получени 2 файла от webshop")
        XCTAssertTrue(b.due(at: t0.addingTimeInterval(60)).isEmpty)
    }
}

@MainActor
final class SettingsModelTests: SessionDropTestCase {
    private func defaults() -> (UserDefaults, () -> Void) {
        let suite = "sessiondrop-settings-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        return (d, { d.removePersistentDomain(forName: suite) })
    }

    func testDefaults() {
        let (d, done) = defaults()
        defer { done() }
        let s = SettingsModel(defaults: d)
        XCTAssertEqual(s.machines, [], "a new install has no machine")
        XCTAssertEqual(s.dropAction, .paste)
        XCTAssertEqual(s.hotkey, .default)
        XCTAssertEqual(s.hotkey?.display, "⌃⌥⌘V")
        XCTAssertTrue(s.receiveFolder.hasSuffix("/Downloads/SessionDrop"))
        XCTAssertFalse(s.launchAtLogin)
        XCTAssertTrue(s.template.hasPrefix("[SessionDrop]"))
    }

    func testEverythingPersists() throws {
        let (d, done) = defaults()
        defer { done() }
        let s = SettingsModel(defaults: d)
        try s.addMachine("buildmac")
        s.removeMachine("devbox")
        s.dropAction = .send
        s.setHotkey(Hotkey(keyCode: 1, modifiers: Hotkey.control | Hotkey.shift))
        s.setReceiveFolder("/tmp/in")
        s.launchAtLogin = true
        XCTAssertTrue(s.setTemplate("[SessionDrop] x {files}"))
        let r = SettingsModel(defaults: d)
        XCTAssertEqual(r.machines, ["buildmac"])
        XCTAssertEqual(r.dropAction, .send)
        XCTAssertEqual(r.hotkey, Hotkey(keyCode: 1, modifiers: Hotkey.control | Hotkey.shift))
        XCTAssertEqual(r.hotkey?.display, "⌃⇧S")
        XCTAssertEqual(r.receiveFolder, "/tmp/in")
        XCTAssertTrue(r.launchAtLogin)
        XCTAssertEqual(r.template, "[SessionDrop] x {files}")
    }

    func testAnUpdateFromV01KeepsTheOldDefaultMachine() {
        // v0.1.0–v0.1.2 did not save the default machine; any other saved key shows that they ran
        let (d, done) = defaults()
        defer { done() }
        d.set(["devbox/s_1": 1.0], forKey: "usage.lastUsed")
        XCTAssertEqual(SettingsModel(defaults: d).machines, ["friday"]) // oss:keep
        XCTAssertEqual(d.stringArray(forKey: "settings.machines"), ["friday"], "saved, so it does not depend on the check again") // oss:keep
    }

    func testAnUpdateKeepsAnEmptyOrChangedList() throws {
        let (d, done) = defaults()
        defer { done() }
        d.set([String](), forKey: "settings.machines")
        d.set(true, forKey: "settings.launchAtLogin")
        XCTAssertEqual(SettingsModel(defaults: d).machines, [])
        d.set(["a", "b"], forKey: "settings.machines")
        XCTAssertEqual(SettingsModel(defaults: d).machines, ["a", "b"])
    }

    func testClearedHotkeyStaysCleared() {
        let (d, done) = defaults()
        defer { done() }
        SettingsModel(defaults: d).setHotkey(nil)
        XCTAssertNil(SettingsModel(defaults: d).hotkey)
    }

    func testDuplicateAndEmptyMachinesAreRefused() throws {
        let (d, done) = defaults()
        defer { done() }
        let s = SettingsModel(defaults: d)
        try s.addMachine("devbox")
        XCTAssertThrowsError(try s.addMachine("devbox")) { XCTAssertEqual($0 as? SettingsError, .duplicateMachine) }
        XCTAssertThrowsError(try s.addMachine("  ")) { XCTAssertEqual($0 as? SettingsError, .emptyMachine) }
        XCTAssertEqual(SettingsError.duplicateMachine.description, "Вече е добавена")
        XCTAssertEqual(s.machines, ["devbox"])
    }

    func testTemplateMustStartWithSessionDropAndIsNotSavedOtherwise() {
        let (d, done) = defaults()
        defer { done() }
        let s = SettingsModel(defaults: d)
        XCTAssertFalse(s.setTemplate("Файлове: {files}"))
        XCTAssertEqual(s.templateError, "Шаблонът трябва да започва с [SessionDrop]")
        XCTAssertEqual(s.template, MessageTemplate.defaultText)
        XCTAssertEqual(SettingsModel(defaults: d).template, MessageTemplate.defaultText)
        XCTAssertTrue(s.setTemplate("[SessionDrop] ok"))
        XCTAssertNil(s.templateError)
        s.resetTemplate()
        XCTAssertEqual(s.template, MessageTemplate.defaultText)
    }
}

extension SettingsModel {
    /// Settings with the machine of the recorded stream (a new install has none).
    static func seeded(_ d: UserDefaults, machines: [String] = ["devbox"]) -> SettingsModel {
        d.set(machines, forKey: "settings.machines")
        return SettingsModel(defaults: d)
    }
}
