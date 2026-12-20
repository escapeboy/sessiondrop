import AppKit
import SwiftUI
import XCTest
@testable import SessionDropAppKit
@testable import SessionDropCore

// v0.1.1: the defects from the owner's acceptance of v0.1.0
// and ADR-0004.

/// Counts `sessiondrop deliver` calls that reach the machine; everything goes on to the recorded replay.
final class CountingTransport: Transport, @unchecked Sendable {
    let inner: any Transport
    private let lock = NSLock()
    private var n = 0

    init(_ inner: any Transport) { self.inner = inner }

    var delivers: Int {
        lock.lock()
        defer { lock.unlock() }
        return n
    }

    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        if commandLine.contains("deliver"), commandLine.contains("--action") {
            lock.lock()
            n += 1
            lock.unlock()
        }
        return try await inner.run(commandLine, input: input, output: output)
    }

    func stream(_ commandLine: String) throws -> LineStream { try inner.stream(commandLine) }
}

extension SettingsModel {
    /// Settings with the machine of the recorded stream (a new install has none).
    static func seeded(_ d: UserDefaults, machines: [String] = ["devbox"]) -> SettingsModel {
        d.set(machines, forKey: "settings.machines")
        return SettingsModel(defaults: d)
    }
}

@MainActor
class AppHarness: SessionDropTestCase {
    var suite = ""
    var counter: CountingTransport?
    var controllers: [StatusItemController] = []
    var windows: [NSWindow] = []

    override func setUp() async throws {
        suite = "sessiondrop-v011-\(UUID().uuidString)"
        _ = NSApplication.shared
    }

    override func tearDown() async throws {
        for c in controllers {
            c.close()
            NSStatusBar.system.removeStatusItem(c.statusItem)
        }
        for w in windows { w.orderOut(nil) }
        controllers = []
        windows = []
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func makeModel() throws -> AppModel {
        let fixture = try ReplayFixture(contentsOf: Fixtures.example)
        let root = FileManager.default.temporaryDirectory
        let counter = CountingTransport(ReplayTransport(fixture: fixture, maxGap: 0))
        self.counter = counter
        let m = AppModel(settings: SettingsModel.seeded(UserDefaults(suiteName: suite)!), list: SessionListModel(),
                         received: ReceivedModel(), clipboard: FakeClipboard(), factory: { name, _ in
                             MachineBackend(name: name, transport: counter, bundle: nil, receiveRoot: root, ledger: nil)
                         })
        m.start(connect: false)
        let s = fixture.allSessionVersions.first { $0.name == "sessiondrop-e2e-rec" && $0.state == "idle" }!
        m.list.setSessions("devbox", [s], at: Date())
        m.list.update("devbox") { $0.status = .connected }
        return m
    }

    /// A status item controller wired like AppRuntime does (close → the controller).
    func makeController(_ m: AppModel) -> StatusItemController {
        var box: StatusItemController?
        let c = StatusItemController(model: m, actions: PopoverActions(close: { box?.close() }))
        box = c
        controllers.append(c)
        // the status item's window appears on a later run-loop pass; a popover shown before that
        // does not open (seen in CI run 50515361815)
        spin(until: { c.statusItem.button?.window?.isVisible == true }, timeout: 2)
        spin(until: { false }, timeout: 0.2)
        return c
    }

    func pb(files: [URL] = [], text: String? = nil) -> NSPasteboard {
        let p = uniquePasteboard()
        p.clearContents()
        if !files.isEmpty { p.writeObjects(files as [NSURL]) }
        if let text { p.setString(text, forType: .string) }
        return p
    }

    /// Puts the first row under the drag location of `c`'s popover content.
    func aimAtFirstRow(_ c: StatusItemController) -> String {
        let row = c.model.list.visibleRows[0]
        c.drag.rowFrames = [row.id: CGRect(x: 0, y: 100, width: 400, height: 64)]
        c.hosting.locationOverride = { _ in CGPoint(x: 50, y: 120) }
        return row.id
    }

    /// Runs the main run loop until `cond` holds or `timeout` passes.
    func spin(until cond: () -> Bool, timeout: TimeInterval = 3) {
        let end = Date().addingTimeInterval(timeout)
        while !cond(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func feedback(_ m: AppModel, _ id: String) -> RowFeedback? {
        spin(until: { m.feedback(for: id).map { !$0.busy } ?? false }, timeout: 10)
        return m.feedback(for: id)
    }
}

// MARK: defect 1: the settings window

@MainActor
final class SettingsWindowTests: AppHarness {
    func testOpenSettingsShowsAWindowWithContentThatCanBeResized() throws {
        let r = AppRuntime(options: LaunchOptions())
        r.model = try makeModel()
        r.openSettings()
        let w = try XCTUnwrap(r.settingsWindow)
        windows.append(w)
        spin(until: { false }, timeout: 0.5)
        w.contentView?.layoutSubtreeIfNeeded()
        let vc = try XCTUnwrap(w.contentViewController)
        let bare = NSHostingView(rootView: SettingsView(model: r.model, loginItem: FakeLoginItem()))
        let resizable: Bool = w.styleMask.contains(.resizable)
        let fitting: NSSize = vc.view.fittingSize
        let bareFitting: NSSize = bare.fittingSize
        print("settings-measure: window=\(w.frame.size) content=\(w.contentLayoutRect.size) vc.fitting=\(fitting) vc.preferred=\(vc.preferredContentSize) minSize=\(w.contentMinSize) maxSize=\(w.contentMaxSize) resizable=\(resizable) screenshotHost.fitting=\(bareFitting)")
        XCTAssertGreaterThanOrEqual(w.contentLayoutRect.height, 400, "the settings window has no room for its content")
        XCTAssertGreaterThanOrEqual(w.contentLayoutRect.width, 500)
        XCTAssertTrue(w.styleMask.contains(.resizable), "the settings window cannot be resized")
        XCTAssertGreaterThan(w.contentMaxSize.height, w.contentLayoutRect.height, "the window cannot grow taller")
        XCTAssertTrue(w.isVisible)
    }

    func testTheWindowIsReusedOnTheSecondOpen() throws {
        let r = AppRuntime(options: LaunchOptions())
        r.model = try makeModel()
        r.openSettings()
        let w = try XCTUnwrap(r.settingsWindow)
        windows.append(w)
        r.openSettings()
        XCTAssertTrue(r.settingsWindow === w)
    }
}

// MARK: defect 2: a drag nearing the status item opens the popover

@MainActor
final class DragApproachControllerTests: AppHarness {
    func testADragEnteringTheZoneOpensThePopoverAsADropTarget() throws {
        let c = makeController(try makeModel())
        c.dragApproach(.open)
        spin(until: { c.popover.isShown })
        XCTAssertTrue(c.popover.isShown)
        XCTAssertTrue(c.openedByDrag)
        XCTAssertEqual(c.model.tab, .sessions)
    }

    func testTheDragLeavingTheZoneClosesAfterTheDelay() throws {
        let c = makeController(try makeModel())
        c.dragCloseDelay = 0.2
        c.dragApproach(.open)
        spin(until: { c.popover.isShown })
        c.dragApproach(.left)
        spin(until: { !c.popover.isShown })
        XCTAssertFalse(c.popover.isShown)
    }

    func testReleasingOutsideThePopoverClosesAfterTheDelay() throws {
        let c = makeController(try makeModel())
        c.dragCloseDelay = 0.2
        c.dragApproach(.open)
        spin(until: { c.popover.isShown })
        c.dragApproach(.ended)
        spin(until: { !c.popover.isShown })
        XCTAssertFalse(c.popover.isShown)
    }

    func testTheDragReachingThePopoverKeepsItOpen() throws {
        let c = makeController(try makeModel())
        c.dragCloseDelay = 0.2
        c.dragApproach(.open)
        spin(until: { c.popover.isShown })
        _ = c.hosting.draggingEntered(FakeDraggingInfo(pb(text: "t")))
        c.dragApproach(.left)
        spin(until: { false }, timeout: 0.6)
        XCTAssertTrue(c.popover.isShown)
    }

    /// Verification of v0.1.1: the drag left the zone, then came back while the close timer ran.
    func testTheDragComingBackToTheZoneCancelsTheClose() throws {
        let c = makeController(try makeModel())
        c.dragCloseDelay = 0.3
        c.dragApproach(.open)
        spin(until: { c.popover.isShown })
        c.dragApproach(.left)
        c.dragApproach(.open)
        spin(until: { false }, timeout: 0.8)
        XCTAssertTrue(c.popover.isShown, "the popover closed during a live drag")
    }

    func testTheDragComingBackToTheIconCancelsTheClose() throws {
        let c = makeController(try makeModel())
        c.dragCloseDelay = 0.3
        let info = FakeDraggingInfo(pb(text: "t"))
        _ = c.overlay.draggingEntered(info)
        spin(until: { c.popover.isShown })
        c.overlay.draggingExited(info)
        _ = c.overlay.draggingEntered(info)
        spin(until: { false }, timeout: 0.8)
        XCTAssertTrue(c.popover.isShown)
    }

    func testTheDragEnteringThePopoverCancelsTheClose() throws {
        let c = makeController(try makeModel())
        c.dragCloseDelay = 0.3
        c.dragApproach(.open)
        spin(until: { c.popover.isShown })
        c.dragApproach(.left)
        _ = c.hosting.draggingEntered(FakeDraggingInfo(pb(text: "t")))
        c.hosting.draggingExited(nil)
        _ = c.hosting.draggingEntered(FakeDraggingInfo(pb(text: "t")))
        spin(until: { false }, timeout: 0.8)
        XCTAssertTrue(c.popover.isShown)
    }

    func testAPopoverOpenedByAClickIsNotClosedByADragLeaving() throws {
        let c = makeController(try makeModel())
        c.dragCloseDelay = 0.2
        c.show(fromDrag: false)
        spin(until: { c.popover.isShown })
        c.dragApproach(.left)
        c.dragApproach(.ended)
        spin(until: { false }, timeout: 0.6)
        XCTAssertTrue(c.popover.isShown)
    }
}

// MARK: defect 3: what closes the popover

@MainActor
final class PopoverCloseTests: AppHarness {
    /// A click in Finder must not close it: AppKit closes a `.transient` popover on any outside
    /// interaction; with `.applicationDefined` the app closes it.
    /// https://developer.apple.com/documentation/appkit/nspopover/behavior-swift.enum/applicationdefined
    func testClicksOutsideDoNotClose() throws {
        let c = makeController(try makeModel())
        XCTAssertEqual(c.popover.behavior, .applicationDefined)
    }

    func testAClickOnTheIconCloses() throws {
        let c = makeController(try makeModel())
        c.toggle()
        spin(until: { c.popover.isShown })
        XCTAssertTrue(c.popover.isShown)
        c.toggle()
        spin(until: { !c.popover.isShown })
        XCTAssertFalse(c.popover.isShown)
    }

    func testTheHotkeyOpensAndCloses() throws {
        let c = makeController(try makeModel())
        c.rawModifiers = { [] }
        c.hotkeyPressed()
        spin(until: { c.popover.isShown })
        XCTAssertTrue(c.popover.isShown)
        c.hotkeyPressed()
        spin(until: { !c.popover.isShown })
        XCTAssertFalse(c.popover.isShown)
    }

    func testEscapeWithAnEmptySearchCloses() throws {
        let c = makeController(try makeModel())
        c.show(fromDrag: false)
        spin(until: { c.popover.isShown })
        c.hosting.rootView.handleEscape()
        spin(until: { !c.popover.isShown })
        XCTAssertFalse(c.popover.isShown)
    }

    func testADragThatOpenedItAndLeftWithoutDroppingClosesAfterTheDelay() throws {
        let c = makeController(try makeModel())
        c.dragCloseDelay = 0.2
        let info = FakeDraggingInfo(pb(text: "t"))
        XCTAssertEqual(c.overlay.draggingEntered(info), .copy)
        spin(until: { c.popover.isShown })
        XCTAssertTrue(c.popover.isShown)
        c.overlay.draggingExited(info)
        spin(until: { !c.popover.isShown })
        XCTAssertFalse(c.popover.isShown)
    }
}

// MARK: defect 4: ⌥ from the hotkey

@MainActor
final class OptionFromHotkeyTests: AppHarness {
    let hotkeyMods: NSEvent.ModifierFlags = [.control, .option, .command]

    func testOptionStillHeldFromTheHotkeyPastes() throws {
        let m = try makeModel()
        let c = makeController(m)
        c.rawModifiers = { self.hotkeyMods }
        c.hotkeyPressed()
        let id = aimAtFirstRow(c)
        let info = FakeDraggingInfo(pb(text: "dropped text"))
        _ = c.hosting.draggingEntered(info)
        XCTAssertFalse(c.drag.optionHeld, "the label must stay Постави")
        XCTAssertTrue(c.hosting.performDragOperation(info))
        XCTAssertEqual(feedback(m, id)?.text, "Поставено в реда за въвеждане")
    }

    func testOptionReleasedAndPressedAgainSends() throws {
        let m = try makeModel()
        let c = makeController(m)
        var mods = hotkeyMods
        c.rawModifiers = { mods }
        c.hotkeyPressed()
        mods = []
        c.pollModifiers()
        mods = [.option]
        let id = aimAtFirstRow(c)
        let info = FakeDraggingInfo(pb(text: "dropped text"))
        _ = c.hosting.draggingEntered(info)
        XCTAssertTrue(c.drag.optionHeld)
        XCTAssertTrue(c.hosting.performDragOperation(info))
        XCTAssertEqual(feedback(m, id)?.text, "Изпратено като съобщение")
    }

    func testOptionHeldWhenADragOpensThePopoverStillSends() throws {
        let m = try makeModel()
        let c = makeController(m)
        c.rawModifiers = { [.option] }
        c.dragApproach(.open)
        let id = aimAtFirstRow(c)
        let info = FakeDraggingInfo(pb(text: "dropped text"))
        XCTAssertTrue(c.hosting.performDragOperation(info))
        XCTAssertEqual(feedback(m, id)?.text, "Изпратено като съобщение")
    }
}

// MARK: defect 5: one drop, one delivery

@MainActor
final class SingleDeliveryTests: AppHarness {
    func testOneDropOnARowDeliversOnce() throws {
        let m = try makeModel()
        let c = makeController(m)
        c.rawModifiers = { [] }
        c.show(fromDrag: true)
        let id = aimAtFirstRow(c)
        let info = FakeDraggingInfo(pb(text: "dropped text"))
        _ = c.hosting.draggingEntered(info)
        _ = c.hosting.draggingUpdated(info)
        XCTAssertTrue(c.hosting.prepareForDragOperation(info))
        XCTAssertTrue(c.hosting.performDragOperation(info))
        c.hosting.concludeDragOperation(info)
        XCTAssertEqual(feedback(m, id)?.text, "Поставено в реда за въвеждане")
        spin(until: { false }, timeout: 0.5)
        XCTAssertEqual(counter?.delivers, 1)
    }

    func testADropOnTheIconThenPostaviDeliversOnce() async throws {
        let m = try makeModel()
        let c = makeController(m)
        let info = FakeDraggingInfo(pb(text: "dropped text"))
        _ = c.overlay.draggingEntered(info)
        XCTAssertTrue(c.overlay.performDragOperation(info))
        XCTAssertEqual(counter?.delivers, 0, "a drop on the icon only waits for a session")
        await m.activate(m.list.visibleRows[0], action: .paste)
        XCTAssertEqual(counter?.delivers, 1)
        XCTAssertNil(m.pending)
    }
}
