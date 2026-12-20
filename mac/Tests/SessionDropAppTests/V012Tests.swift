import AppKit
import SwiftUI
import XCTest
@testable import SessionDropAppKit
@testable import SessionDropCore

// v0.1.2: the defect from the owner's second laptop acceptance (⌘A and ⌘V do nothing in the settings window) and the auto-close after a
// successful drop (design §6).

/// Answers `sessiondrop deliver` with a fixed result; everything else goes to the recorded replay.
final class ScriptedDeliverTransport: Transport, @unchecked Sendable {
    let inner: any Transport
    let status: Int32
    let stdout: String

    init(_ inner: any Transport, status: Int32, stdout: String) {
        self.inner = inner
        self.status = status
        self.stdout = stdout
    }

    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        if commandLine.contains("deliver"), commandLine.contains("--action") {
            return ProcessResult(status: status, stdout: Data(stdout.utf8))
        }
        return try await inner.run(commandLine, input: input, output: output)
    }

    func stream(_ commandLine: String) throws -> LineStream { try inner.stream(commandLine) }
}

@MainActor
class V012Harness: AppHarness {
    /// The general pasteboard is the real one (a text view pastes only from it): keep what was there.
    private var savedPasteboard: [NSPasteboardItem] = []

    override func setUp() async throws {
        try await super.setUp()
        NSApp.setActivationPolicy(.accessory)
        savedPasteboard = NSPasteboard.general.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        } ?? []
    }

    override func tearDown() async throws {
        let g = NSPasteboard.general
        g.clearContents()
        if !savedPasteboard.isEmpty { g.writeObjects(savedPasteboard) }
        NSApp.mainMenu = nil
        try await super.tearDown()
    }

    func makeModel(deliverStatus: Int32, deliverStdout: String) throws -> AppModel {
        let fixture = try ReplayFixture(contentsOf: Fixtures.example)
        let root = FileManager.default.temporaryDirectory
        let t = ScriptedDeliverTransport(ReplayTransport(fixture: fixture, maxGap: 0), status: deliverStatus,
                                         stdout: deliverStdout)
        let m = AppModel(settings: SettingsModel.seeded(UserDefaults(suiteName: suite)!), list: SessionListModel(),
                         received: ReceivedModel(), clipboard: FakeClipboard(), factory: { name, _ in
                             MachineBackend(name: name, transport: t, bundle: nil, receiveRoot: root, ledger: nil)
                         })
        m.start(connect: false)
        let s = fixture.allSessionVersions.first { $0.name == "sessiondrop-e2e-rec" && $0.state == "idle" }!
        m.list.setSessions("devbox", [s], at: Date())
        m.list.update("devbox") { $0.status = .connected }
        return m
    }

    /// A key press with ⌘ as the window server would deliver it to the app.
    func commandKey(_ ch: String, _ keyCode: UInt16, in w: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                         characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: keyCode)!
    }

    /// Presses ⌘<key> in `w`. In the active app the event goes the full way (`NSApp.sendEvent`: key window,
    /// then the main menu). When the session cannot activate the test process (the CI Mac sits at the
    /// login window), the command is looked up in `NSApp.mainMenu` by its key, as AppKit does, and sent to
    /// the first responder of the real window. Without an Edit menu both paths do nothing.
    func press(_ ch: String, _ keyCode: UInt16, in w: NSWindow) {
        let e = commandKey(ch, keyCode, in: w)
        if w.isKeyWindow {
            print("v012-key: path=sendEvent key=\(ch)")
            NSApp.sendEvent(e)
            return
        }
        print("v012-key: path=menu-lookup key=\(ch) (window not key, front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"))")
        let items = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
        guard let item = items.first(where: { $0.keyEquivalent == ch && $0.keyEquivalentModifierMask == .command }),
              let action = item.action else { return }
        XCTAssertTrue(NSApp.sendAction(action, to: w.firstResponder, from: item), "no responder handled \(action)")
    }

    func views<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        var out: [T] = []
        if let t = v as? T { out.append(t) }
        for s in v.subviews { out += views(type, in: s) }
        return out
    }

    /// Key events reach the first responder only in the key window of the active app. The test process
    /// starts in the background on the runner, so it asks to be activated like a regular app would.
    func makeKey(_ w: NSWindow) {
        NSApp.setActivationPolicy(.regular)
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
        spin(until: { NSApp.isActive && w.isKeyWindow }, timeout: 5)
        if !w.isKeyWindow { w.makeKey() }
        print("v012-key: active=\(NSApp.isActive) key=\(w.isKeyWindow) keyWindow=\(String(describing: NSApp.keyWindow)) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-")")
    }

    func setClipboard(_ s: String) {
        let g = NSPasteboard.general
        g.clearContents()
        g.setString(s, forType: .string)
    }

    /// Drops text on the first row of a shown popover.
    func dropOnFirstRow(_ c: StatusItemController) -> String {
        let id = aimAtFirstRow(c)
        let info = FakeDraggingInfo(pb(text: "dropped text"))
        _ = c.hosting.draggingEntered(info)
        _ = c.hosting.draggingUpdated(info)
        XCTAssertTrue(c.hosting.prepareForDragOperation(info))
        XCTAssertTrue(c.hosting.performDragOperation(info))
        c.hosting.concludeDragOperation(info)
        return id
    }
}

// MARK: ⌘A / ⌘V in the real windows

@MainActor
final class EditKeysTests: V012Harness {
    func openSettings() throws -> (AppRuntime, NSWindow) {
        MainMenu.install()
        let r = AppRuntime(options: LaunchOptions())
        r.model = try makeModel()
        r.openSettings()
        let w = try XCTUnwrap(r.settingsWindow)
        windows.append(w)
        makeKey(w)
        spin(until: { false }, timeout: 0.3)
        return (r, w)
    }

    func testTheMainMenuHasTheEditCommands() {
        MainMenu.install()
        let items = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items) ?? []
        let keys = Set(items.map { "\($0.keyEquivalentModifierMask.contains(.shift) ? "⇧" : "")\($0.keyEquivalent):\($0.action.map(NSStringFromSelector) ?? "")" })
        for k in ["z:undo:", "⇧z:redo:", "x:cut:", "c:copy:", "v:paste:", "a:selectAll:"] {
            XCTAssertTrue(keys.contains(k), "missing \(k) in \(keys.sorted())")
        }
    }

    func testCommandAAndCommandVInTheTemplateEditor() throws {
        let (_, w) = try openSettings()
        let editor = try XCTUnwrap(views(NSTextView.self, in: w.contentView!).first { $0.isEditable && !$0.isFieldEditor },
                                   "no template editor in the settings window")
        XCTAssertTrue(w.makeFirstResponder(editor))
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        let length = (editor.string as NSString).length
        XCTAssertGreaterThan(length, 0)

        press("a", 0, in: w)
        spin(until: { editor.selectedRange().length == length }, timeout: 1)
        XCTAssertEqual(editor.selectedRange().length, length, "⌘A selected \(editor.selectedRange().length) of \(length)")

        setClipboard("[SessionDrop] PASTE-TEST")
        press("v", 9, in: w)
        spin(until: { editor.string == "[SessionDrop] PASTE-TEST" }, timeout: 1)
        XCTAssertEqual(editor.string, "[SessionDrop] PASTE-TEST", "⌘V did not replace the selection")
    }

    func testCommandVInTheSSHAliasField() throws {
        let (r, w) = try openSettings()
        let field = try XCTUnwrap(views(NSTextField.self, in: w.contentView!).first { $0.isEditable },
                                  "no editable text field in the settings window")
        XCTAssertTrue(w.makeFirstResponder(field))
        setClipboard("buildmac-test")
        press("v", 9, in: w)
        spin(until: { field.stringValue == "buildmac-test" }, timeout: 1)
        XCTAssertEqual((field.currentEditor() as? NSTextView)?.string ?? field.stringValue, "buildmac-test")
        XCTAssertEqual(r.model.settings.machines.contains("buildmac-test"), false, "pasting must not add the machine")
    }

    func testCommandVInTheSearchFieldPastesTextAndDeliversNothing() throws {
        MainMenu.install()
        let m = try makeModel()
        let c = makeController(m)
        c.show(fromDrag: false)
        spin(until: { c.popover.isShown })
        let w = try XCTUnwrap(c.hosting.window)
        makeKey(w)
        let field = try XCTUnwrap(views(NSTextField.self, in: c.hosting).first { $0.isEditable }, "no search field")
        XCTAssertTrue(w.makeFirstResponder(field))
        setClipboard("sessiondrop-e2e")
        press("v", 9, in: w)
        spin(until: { m.list.query == "sessiondrop-e2e" }, timeout: 1)
        XCTAssertEqual(m.list.query, "sessiondrop-e2e", "⌘V did not paste into the search field")
        spin(until: { false }, timeout: 0.5)
        XCTAssertEqual(counter?.delivers, 0, "⌘V in the search field delivered to a session")
        XCTAssertNil(m.feedback(for: m.list.visibleRows.first?.id ?? ""))
        XCTAssertTrue(c.popover.isShown)
    }
}

// MARK: auto-close after a successful drop

@MainActor
final class AutoCloseTests: V012Harness {
    func controller(_ m: AppModel, fromDrag: Bool = true, hotkey: Bool = false) -> StatusItemController {
        let c = makeController(m)
        c.rawModifiers = { [] }
        c.deliveredCloseDelay = 0.2
        c.dragCloseDelay = 60
        var at = NSPoint(x: 100, y: 100)
        c.pointerLocation = { at }
        movePointer = { at.x += $0 }
        if hotkey { c.hotkeyPressed() } else { c.show(fromDrag: fromDrag) }
        spin(until: { c.popover.isShown })
        return c
    }

    var movePointer: (CGFloat) -> Void = { _ in }

    func mouseMoved(_ c: StatusItemController) {
        let e = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: c.hosting.window?.windowNumber ?? 0, context: nil, eventNumber: 0,
                                   clickCount: 0, pressure: 0)!
        c.hosting.mouseMoved(with: e)
    }

    func testADragOpenedPopoverClosesAfterAPaste() throws {
        let m = try makeModel()
        let c = controller(m)
        let id = dropOnFirstRow(c)
        XCTAssertEqual(feedback(m, id)?.text, "Поставено в реда за въвеждане")
        spin(until: { !c.popover.isShown }, timeout: 2)
        XCTAssertFalse(c.popover.isShown, "the popover stayed open after a successful drop")
    }

    func testADragOpenedPopoverClosesAfterASentMessage() throws {
        let m = try makeModel(deliverStatus: 0, deliverStdout: #"{"level":"S","held":"no","v":1}"#)
        let c = controller(m)
        let id = dropOnFirstRow(c)
        XCTAssertEqual(feedback(m, id)?.text, "Изпратено като съобщение")
        spin(until: { !c.popover.isShown }, timeout: 2)
        XCTAssertFalse(c.popover.isShown)
    }

    func assertStaysOpen(_ c: StatusItemController, _ why: String) {
        spin(until: { false }, timeout: 0.6)
        XCTAssertTrue(c.popover.isShown, why)
    }

    func testOnlyTheClipboardKeepsItOpen() throws {
        let m = try makeModel(deliverStatus: 0, deliverStdout: #"{"level":"C","reason":"no-tmux-pane; socket-disabled","v":1}"#)
        let c = controller(m)
        let id = dropOnFirstRow(c)
        XCTAssertEqual(feedback(m, id)?.text, "Качено, пътят е в clipboard-а")
        assertStaysOpen(c, "closed after an only-clipboard result")
    }

    func testAnErrorKeepsItOpen() throws {
        let m = try makeModel(deliverStatus: 3, deliverStdout: #"{"error":{"code":3,"message":"deliver: no session s_000000"},"v":1}"#)
        let c = controller(m)
        let id = dropOnFirstRow(c)
        XCTAssertEqual(feedback(m, id)?.tone, .red)
        assertStaysOpen(c, "closed after an error")
    }

    func testAHeldMessageKeepsItOpen() throws {
        let m = try makeModel(deliverStatus: 0, deliverStdout: #"{"level":"S","held":"yes","v":1}"#)
        let c = controller(m)
        let id = dropOnFirstRow(c)
        XCTAssertEqual(feedback(m, id)?.tone, .orange)
        assertStaysOpen(c, "closed while the message waits for approval")
    }

    func testOpenedByAClickItDoesNotClose() throws {
        let m = try makeModel()
        let c = controller(m, fromDrag: false)
        let id = dropOnFirstRow(c)
        XCTAssertEqual(feedback(m, id)?.text, "Поставено в реда за въвеждане")
        assertStaysOpen(c, "a popover opened by a click closed by itself")
    }

    func testOpenedByTheHotkeyItDoesNotClose() throws {
        let m = try makeModel()
        let c = controller(m, hotkey: true)
        let id = dropOnFirstRow(c)
        XCTAssertEqual(feedback(m, id)?.text, "Поставено в реда за въвеждане")
        assertStaysOpen(c, "a popover opened by the hotkey closed by itself")
    }

    func testANewDragStopsTheTimer() throws {
        let m = try makeModel()
        let c = controller(m)
        c.deliveredCloseDelay = 0.5
        let id = dropOnFirstRow(c)
        XCTAssertNotNil(feedback(m, id))
        XCTAssertTrue(c.deliveredClosePending)
        _ = c.hosting.draggingEntered(FakeDraggingInfo(pb(text: "second")))
        assertStaysOpen(c, "a new drag over the popover did not stop the close")
    }

    func testANewDragNearTheIconStopsTheTimer() throws {
        let m = try makeModel()
        let c = controller(m)
        c.deliveredCloseDelay = 0.5
        let id = dropOnFirstRow(c)
        XCTAssertNotNil(feedback(m, id))
        c.dragApproach(.open)
        assertStaysOpen(c, "a new drag towards the icon did not stop the close")
    }

    func testMovingTheMouseOverItStopsTheTimer() throws {
        let m = try makeModel()
        let c = controller(m)
        XCTAssertTrue(c.hosting.trackingAreas.contains { $0.options.contains(.mouseMoved) && $0.owner === c.hosting },
                      "the popover content does not track mouse moves")
        c.deliveredCloseDelay = 0.5
        let id = dropOnFirstRow(c)
        XCTAssertNotNil(feedback(m, id))
        movePointer(20)
        mouseMoved(c)
        assertStaysOpen(c, "moving the mouse over the popover did not stop the close")
    }

    func testAMoveUnderThreePointsDoesNotStopIt() throws {
        let m = try makeModel()
        let c = controller(m)
        let id = dropOnFirstRow(c)
        XCTAssertNotNil(feedback(m, id))
        movePointer(1)
        mouseMoved(c)
        spin(until: { !c.popover.isShown }, timeout: 2)
        XCTAssertFalse(c.popover.isShown)
    }
}
