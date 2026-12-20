import AppKit
import XCTest
@testable import SessionDropAppKit
@testable import SessionDropCore

// macOS only (the target does not exist on Linux). Criteria 3.3 (partial), 3.4, 3.5, 3.6.

func uniquePasteboard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("sessiondrop-test-\(UUID().uuidString)"))
}

func tempFile(_ name: String = "a.txt", _ content: String = "hello") throws -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("sessiondropapp-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    let f = d.appendingPathComponent(name)
    try Data(content.utf8).write(to: f)
    return f
}

// MARK: 3.4 pasteboard

final class PasteboardTests: SessionDropTestCase {
    func testFilesAreReadAsFileURLs() throws {
        let pb = uniquePasteboard()
        defer { pb.releaseGlobally() }
        let f = try tempFile()
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([f as NSURL]))
        guard case let .files(urls) = PasteboardReader.content(from: pb) else { return XCTFail("not files") }
        XCTAssertEqual(urls.map(\.lastPathComponent), ["a.txt"])
    }

    func testTiffImageIsConvertedToPNG() throws {
        let pb = uniquePasteboard()
        defer { pb.releaseGlobally() }
        let img = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { r in
            NSColor.red.setFill()
            r.fill()
            return true
        }
        pb.clearContents()
        pb.setData(img.tiffRepresentation, forType: .tiff)
        guard case let .image(png) = PasteboardReader.content(from: pb) else { return XCTFail("not an image") }
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertNotNil(NSBitmapImageRep(data: png))
    }

    func testPNGDataIsKept() throws {
        let pb = uniquePasteboard()
        defer { pb.releaseGlobally() }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = rep.representation(using: .png, properties: [:])!
        pb.clearContents()
        pb.setData(png, forType: .png)
        XCTAssertEqual(PasteboardReader.content(from: pb), .image(png))
    }

    func testTextAndEmpty() {
        let pb = uniquePasteboard()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        XCTAssertEqual(PasteboardReader.content(from: pb), .empty)
        XCTAssertFalse(PasteboardReader.canAccept(pb))
        pb.setString("привет", forType: .string)
        XCTAssertEqual(PasteboardReader.content(from: pb), .text("привет"))
        XCTAssertTrue(PasteboardReader.canAccept(pb))
    }

    func testFilesWinOverTextAndImage() throws {
        let pb = uniquePasteboard()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.writeObjects([try tempFile() as NSURL])
        pb.setString("a.txt", forType: .string)
        XCTAssertEqual(PasteboardReader.dropItems(from: pb).count, 1)
        if case .fileURL = PasteboardReader.dropItems(from: pb)[0] {} else { XCTFail("expected a file") }
    }

    func testClipboardWritesRemotePathsAsText() throws {
        let pb = uniquePasteboard()
        defer { pb.releaseGlobally() }
        let c = PasteboardClipboard(pb)
        try c.writeText("/home/dev/src/x/.sessiondrop/inbox/1-a.txt")
        XCTAssertEqual(try c.read(), .text("/home/dev/src/x/.sessiondrop/inbox/1-a.txt"))
    }
}

// MARK: 3.5 quarantine

final class QuarantineTests: SessionDropTestCase {
    func testAttributeIsSet() throws {
        let f = try tempFile()
        XCTAssertNil(Quarantine.read(f))
        try Quarantine.apply(to: f, now: Date(timeIntervalSince1970: 1_800_000_000))
        let v = try XCTUnwrap(Quarantine.read(f))
        XCTAssertTrue(v.hasPrefix("0081;"), v)
        XCTAssertTrue(v.contains(";SessionDrop;"), v)
        XCTAssertTrue(v.contains(String(1_800_000_000, radix: 16)), v)
    }

    func testMissingFileThrows() {
        XCTAssertThrowsError(try Quarantine.apply(to: URL(fileURLWithPath: "/nonexistent/sessiondrop-x")))
    }

    /// The path a received file takes: the receiver sets the attribute before it links the file in.
    @MainActor
    func testReceivedFileGetsTheAttributeFromTheReceiver() async throws {
        let fixture = try ReplayFixture(contentsOf: Fixtures.example)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sessiondropapp-recv-\(UUID().uuidString.prefix(8))")
        let suite = "sessiondrop-q-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let m = AppModel(settings: SettingsModel.seeded(UserDefaults(suiteName: suite)!), list: SessionListModel(),
                         received: ReceivedModel(), clipboard: FakeClipboard(), factory: { name, _ in
                             MachineBackend(name: name, transport: ReplayTransport(fixture: fixture, maxGap: 0), bundle: nil,
                                            receiveRoot: root, ledger: nil, quarantine: SystemQuarantine())
                         })
        var paths: [String] = []
        m.onReceivedFile = { f in
            XCTAssertNil(f.quarantineError)
            paths.append(f.path)
        }
        m.start()
        let end = Date().addingTimeInterval(20)
        while paths.isEmpty && Date() < end { try await Task.sleep(nanoseconds: 50_000_000) }
        await m.stop()
        let p = try XCTUnwrap(paths.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: p))
        XCTAssertNotNil(Quarantine.read(URL(fileURLWithPath: p)))
    }
}

enum Fixtures {
    static let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Fixtures/recorded/example.jsonl")
}

// MARK: 3.6 settings

final class FakeLoginItem: LoginItemControlling {
    var isEnabled = false
    var fail = false
    func set(_ on: Bool) throws {
        if fail { throw SessionDropError.local("refused") }
        isEnabled = on
    }
}

@MainActor
final class SettingsPersistenceTests: SessionDropTestCase {
    func testEverySettingSurvivesARestart() throws {
        let suite = "sessiondrop-settings-app-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = SettingsModel(defaults: d)
        try s.addMachine("buildmac")
        s.dropAction = .send
        s.setHotkey(Hotkey(keyCode: 11, modifiers: Hotkey.control | Hotkey.option))
        s.setReceiveFolder("/tmp/sessiondrop-in")
        s.launchAtLogin = true
        XCTAssertTrue(s.setTemplate("[SessionDrop] нов {files}"))
        let r = SettingsModel(defaults: UserDefaults(suiteName: suite)!)
        XCTAssertEqual(r.machines, ["buildmac"])
        XCTAssertEqual(r.dropAction, .send)
        XCTAssertEqual(r.hotkey?.display, "⌃⌥B")
        XCTAssertEqual(r.receiveFolder, "/tmp/sessiondrop-in")
        XCTAssertTrue(r.launchAtLogin)
        XCTAssertEqual(r.template, "[SessionDrop] нов {files}")
    }

    func testGlobalHotkeyRegistersAndUnregisters() {
        let hk = Hotkey(keyCode: 111, modifiers: Hotkey.control | Hotkey.option | Hotkey.shift | Hotkey.cmd) // ⌃⌥⇧⌘F12
        XCTAssertTrue(GlobalHotkey.shared.register(hk) {})
        GlobalHotkey.shared.unregister()
        XCTAssertTrue(GlobalHotkey.shared.register(nil) {})
    }

    func testHelperBundleReadsTheVersionFile() throws {
        let res = FileManager.default.temporaryDirectory.appendingPathComponent("sessiondropapp-res-\(UUID().uuidString.prefix(8))")
        let h = res.appendingPathComponent("helpers")
        try FileManager.default.createDirectory(at: h, withIntermediateDirectories: true)
        try Data("v0.1.0\n".utf8).write(to: h.appendingPathComponent("VERSION"))
        let b = AppRuntime.helperBundle(resources: res)
        XCTAssertEqual(b?.version, "v0.1.0")
        XCTAssertEqual(b?.binary(for: "linux-amd64").lastPathComponent, "sessiondrop-linux-amd64")
        XCTAssertNil(AppRuntime.helperBundle(resources: res.appendingPathComponent("nope")))
    }

    func testLaunchOptions() {
        let o = LaunchOptions.parse(["SessionDropApp", "--replay", "/a.jsonl", "--screenshot-states", "/out"])
        XCTAssertEqual(o.replay?.path, "/a.jsonl")
        XCTAssertEqual(o.screenshotDir?.path, "/out")
        XCTAssertEqual(LaunchOptions.parse(["SessionDropApp"]), LaunchOptions())
    }
}

// MARK: 3.3 (partial) drag destinations driven with prepared pasteboards

final class FakeDraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    init(_ pb: NSPasteboard) { draggingPasteboard = pb }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}

@MainActor
final class DragDestinationTests: SessionDropTestCase {
    private var suite = ""

    override func setUp() async throws { suite = "sessiondrop-drag-\(UUID().uuidString)" }
    override func tearDown() async throws { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

    private func makeModel() throws -> AppModel {
        let fixture = try ReplayFixture(contentsOf: Fixtures.example)
        let root = FileManager.default.temporaryDirectory
        let m = AppModel(settings: SettingsModel.seeded(UserDefaults(suiteName: suite)!), list: SessionListModel(),
                         received: ReceivedModel(), clipboard: FakeClipboard(), factory: { name, _ in
                             MachineBackend(name: name, transport: ReplayTransport(fixture: fixture, maxGap: 0), bundle: nil,
                                            receiveRoot: root, ledger: nil)
                         })
        m.start(connect: false)
        let s = fixture.allSessionVersions.first { $0.name == "sessiondrop-e2e-rec" && $0.state == "idle" }!
        m.list.setSessions("devbox", [s], at: Date())
        m.list.update("devbox") { $0.status = .connected }
        return m
    }

    private func pb(files: [URL] = [], text: String? = nil) -> NSPasteboard {
        let p = uniquePasteboard()
        p.clearContents()
        if !files.isEmpty { p.writeObjects(files as [NSURL]) }
        if let text { p.setString(text, forType: .string) }
        return p
    }

    func testStatusItemOpensThePopoverWhenAFileEntersAndKeepsTheDropPending() throws {
        let m = try makeModel()
        var opened: [Bool] = []
        let handler = IconDropHandler(model: m, openPopover: { opened.append($0) })
        let overlay = DropOverlayView(frame: NSRect(x: 0, y: 0, width: 24, height: 22))
        overlay.handler = handler
        let info = FakeDraggingInfo(pb(files: [try tempFile()]))
        XCTAssertEqual(overlay.draggingEntered(info), .copy)
        XCTAssertEqual(opened, [true])
        XCTAssertTrue(overlay.performDragOperation(info))
        guard case let .files(u)? = m.pending else { return XCTFail("no pending files") }
        XCTAssertEqual(u.count, 1)
        XCTAssertEqual(m.tab, .sessions)
    }

    func testImageAndTextAreAcceptedAndOtherTypesAreNot() throws {
        let m = try makeModel()
        var opened = 0
        let overlay = DropOverlayView(frame: .zero)
        overlay.handler = IconDropHandler(model: m, openPopover: { _ in opened += 1 })
        let text = FakeDraggingInfo(pb(text: "hello"))
        XCTAssertEqual(overlay.draggingEntered(text), .copy)
        let img = uniquePasteboard()
        img.clearContents()
        img.setData(NSImage(size: NSSize(width: 4, height: 4), flipped: false) { _ in true }.tiffRepresentation, forType: .tiff)
        XCTAssertEqual(overlay.draggingEntered(FakeDraggingInfo(img)), .copy)
        let other = uniquePasteboard()
        other.clearContents()
        other.setData(Data([1]), forType: NSPasteboard.PasteboardType("x.sessiondrop.unknown"))
        XCTAssertEqual(overlay.draggingEntered(FakeDraggingInfo(other)), [])
        XCTAssertEqual(opened, 2)
    }

    func testTheOverlayLetsClicksThrough() {
        XCTAssertNil(DropOverlayView(frame: NSRect(x: 0, y: 0, width: 10, height: 10)).hitTest(NSPoint(x: 5, y: 5)))
    }

    private func hosting(_ m: AppModel, option: Bool) -> (PopoverHostingView, DragState, String) {
        let drag = DragState()
        let v = PopoverHostingView(rootView: PopoverRootView(model: m, drag: drag, actions: PopoverActions()))
        v.model = m
        v.drag = drag
        let row = m.list.visibleRows[0]
        drag.rowFrames = [row.id: CGRect(x: 0, y: 100, width: 400, height: 64)]
        v.locationOverride = { _ in CGPoint(x: 50, y: 120) }
        v.modifierProvider = { option ? [.option] : [] }
        return (v, drag, row.id)
    }

    private func waitForFeedback(_ m: AppModel, _ id: String) async throws -> RowFeedback? {
        let end = Date().addingTimeInterval(10)
        while m.feedback(for: id) == nil, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        return m.feedback(for: id)
    }

    func testDropOnARowPastesWithTheDefaultAction() async throws {
        let m = try makeModel()
        let (v, drag, id) = hosting(m, option: false)
        let info = FakeDraggingInfo(pb(text: "dropped text"))
        XCTAssertEqual(v.draggingEntered(info), .copy)
        XCTAssertEqual(drag.targetRowID, id)
        XCTAssertTrue(v.performDragOperation(info))
        let f = try await waitForFeedback(m, id)
        XCTAssertEqual(f?.text, "Поставено в реда за въвеждане")
        XCTAssertNil(drag.targetRowID)
    }

    func testOptionAtTheDropPicksSend() async throws {
        let m = try makeModel()
        let (v, drag, id) = hosting(m, option: true)
        let info = FakeDraggingInfo(pb(text: "dropped text"))
        _ = v.draggingEntered(info)
        XCTAssertTrue(drag.optionHeld)
        XCTAssertTrue(v.performDragOperation(info))
        let f = try await waitForFeedback(m, id)
        XCTAssertEqual(f?.text, "Изпратено като съобщение")
    }

    func testDropOutsideRowsKeepsContentPending() throws {
        let m = try makeModel()
        let (v, _, _) = hosting(m, option: false)
        v.locationOverride = { _ in CGPoint(x: 5, y: 5) }
        XCTAssertTrue(v.performDragOperation(FakeDraggingInfo(pb(text: "t"))))
        XCTAssertEqual(m.pending, .text("t"))
    }

    func testFolderDroppedOnARowIsRefused() async throws {
        let m = try makeModel()
        let (v, _, id) = hosting(m, option: false)
        XCTAssertTrue(v.performDragOperation(FakeDraggingInfo(pb(files: [FileManager.default.temporaryDirectory]))))
        let f = try await waitForFeedback(m, id)
        XCTAssertEqual(f?.text, "Папки не се поддържат")
    }
}

/// The expected texts are Bulgarian (docs/design.md); every test starts in Bulgarian, whatever the
/// language of the machine that runs it. A test of English text sets `.en` itself.
class SessionDropTestCase: XCTestCase {
    override func setUp() {
        super.setUp()
        UILanguage.current = .bg
    }
}
