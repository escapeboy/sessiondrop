import AppKit
import Observation
import os
import SessionDropCore
import SwiftUI

/// Drag events for the owner (`log stream --predicate 'subsystem == "net.fleetq.sessiondrop"'`): event
/// names, pasteboard kinds and counts only, never file names or contents.
/// https://developer.apple.com/documentation/os/logger
enum DragLog {
    static let logger = Logger(subsystem: "net.fleetq.sessiondrop", category: "drag")
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]

    /// What kind of content a pasteboard offers, from its types alone (no data is read).
    static func kind(_ pb: NSPasteboard) -> String {
        let t = pb.types ?? []
        if t.contains(.fileURL) { return "files" }
        if t.contains(.png) || t.contains(.tiff) { return "image" }
        if t.contains(.string) { return "text" }
        return "other"
    }

    static func event(_ name: String, _ pb: NSPasteboard? = nil, result: String = "-") {
        lock.lock()
        let n = (counts[name] ?? 0) + 1
        counts[name] = n
        lock.unlock()
        let kind = pb.map(kind) ?? "-"
        let items = pb?.pasteboardItems?.count ?? 0
        logger.notice("\(name, privacy: .public) kind=\(kind, privacy: .public) items=\(items, privacy: .public) result=\(result, privacy: .public) count=\(n, privacy: .public)")
    }
}

/// Watches mouse presses in other apps and asks `DragApproach` whether a drag is coming to the
/// status item (ADR-0004). Global monitors for mouse events need no Accessibility permission; key
/// events would ("Key-related events may only be monitored if accessibility is enabled").
/// https://developer.apple.com/documentation/appkit/nsevent/addglobalmonitorforevents(matching:handler:)
@MainActor
final class DragApproachMonitor {
    var iconFrame: () -> CGRect? = { nil }
    var onAction: (DragApproach.Action) -> Void = { _ in }
    private var logic = DragApproach()
    private var monitor: Any?
    private var timer: Timer?
    private var cached: (changeCount: Int, ok: Bool)?
    /// https://developer.apple.com/documentation/appkit/nspasteboard/name-swift.struct/drag
    private let pasteboard = NSPasteboard(name: .drag)

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] e in
            let type = e.type
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(type) } }
        }
        DragLog.event(monitor == nil ? "approach monitor-failed" : "approach monitor-started")
    }

    private func handle(_ type: NSEvent.EventType) {
        switch type {
        case .leftMouseDown:
            logic.mouseDown(changeCount: pasteboard.changeCount)
            // While a drag session runs, the dragged events may go to the drag source only; polling
            // the pointer while the button is down does not depend on them.
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.poll() }
            }
        case .leftMouseDragged:
            sample()
        case .leftMouseUp:
            finish()
        default:
            break
        }
    }

    private func poll() {
        // bit 0 is the left button: https://developer.apple.com/documentation/appkit/nsevent/pressedmousebuttons
        if NSEvent.pressedMouseButtons & 1 == 0 { finish() } else { sample() }
    }

    private func sample() {
        let cc = pasteboard.changeCount
        let a = logic.sample(pointer: NSEvent.mouseLocation, changeCount: cc, acceptable: acceptable(cc), icon: iconFrame())
        report(a)
    }

    /// Types only: reading the data of another app's drag could resolve file promises.
    private func acceptable(_ cc: Int) -> Bool {
        if let c = cached, c.changeCount == cc { return c.ok }
        let ok = pasteboard.availableType(from: PasteboardReader.dragTypes) != nil
        cached = (cc, ok)
        return ok
    }

    private func finish() {
        timer?.invalidate()
        timer = nil
        report(logic.mouseUp())
    }

    private func report(_ a: DragApproach.Action) {
        guard a != .none else { return }
        DragLog.event("approach \(a)", pasteboard)
        onAction(a)
    }
}

/// Hover state of a drag over the popover rows (design §2 "Цел за пускане").
@MainActor
@Observable
public final class DragState {
    public var targetRowID: String?
    public var optionHeld = false
    @ObservationIgnored public var rowFrames: [String: CGRect] = [:]

    public init() {}

    /// Row under `p` (top-left origin, the coordinate space of the SwiftUI root).
    public func row(at p: CGPoint) -> String? {
        rowFrames.first { $0.value.contains(p) }?.key
    }
}

/// What the status item does with a drag (design §6): opens the popover on enter, keeps dropped
/// content as pending. Separate from the NSView so that tests can drive it with a pasteboard.
@MainActor
public final class IconDropHandler {
    public let model: AppModel
    public var openPopover: (_ fromDrag: Bool) -> Void
    public var scheduleClose: () -> Void
    public private(set) var openedPopover = false

    public init(model: AppModel, openPopover: @escaping (Bool) -> Void = { _ in }, scheduleClose: @escaping () -> Void = {}) {
        self.model = model
        self.openPopover = openPopover
        self.scheduleClose = scheduleClose
    }

    public func entered(_ pb: NSPasteboard) -> NSDragOperation {
        guard PasteboardReader.canAccept(pb) else { return [] }
        openedPopover = true
        openPopover(true)
        return .copy
    }

    public func exited() {
        if openedPopover { scheduleClose() }
    }

    public func performDrop(_ pb: NSPasteboard) -> Bool {
        let items = PasteboardReader.dropItems(from: pb)
        guard !items.isEmpty else { return false }
        return model.drop(items) == nil
    }
}

/// Transparent view laid over the status item's button: the button class is the system's, so the
/// destination lives in a subview. Clicks pass through (`hitTest` returns nil).
/// https://developer.apple.com/documentation/appkit/nsdraggingdestination
public final class DropOverlayView: NSView {
    public var handler: IconDropHandler?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes(PasteboardReader.dragTypes)
    }

    public required init?(coder: NSCoder) { fatalError("not used") }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        MainActor.assumeIsolated {
            let op = handler?.entered(sender.draggingPasteboard) ?? []
            DragLog.event("icon draggingEntered", sender.draggingPasteboard, result: op.isEmpty ? "refused" : "copy")
            return op
        }
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        MainActor.assumeIsolated { PasteboardReader.canAccept(sender.draggingPasteboard) ? .copy : [] }
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        DragLog.event("icon draggingExited", sender?.draggingPasteboard)
        MainActor.assumeIsolated { handler?.exited() }
    }

    public override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        MainActor.assumeIsolated {
            let ok = handler?.performDrop(sender.draggingPasteboard) ?? false
            DragLog.event("icon performDragOperation", sender.draggingPasteboard, result: ok ? "pending" : "refused")
            return ok
        }
    }
}

/// Hosts the popover content and makes the rows drop targets: the row under the cursor comes from the
/// frames the SwiftUI side reports. ⌥ at the moment of the drop turns "Постави" into "Изпрати".
public final class PopoverHostingView: NSHostingView<PopoverRootView> {
    public var model: AppModel!
    public var drag: DragState!
    public var modifierProvider: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    /// Test hook: where the drag is, in the top-left coordinate space of the content.
    public var locationOverride: ((NSDraggingInfo) -> CGPoint)?
    public var onDragEntered: (() -> Void)?
    public var onDragExited: (() -> Void)?
    /// The mouse moved over the popover (not during a drag).
    public var onPointerMoved: (() -> Void)?

    public required init(rootView: PopoverRootView) {
        super.init(rootView: rootView)
        registerForDraggedTypes(PasteboardReader.dragTypes)
        // one area for the whole life of the view: .inVisibleRect follows the view's size by itself
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    public override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onPointerMoved?()
    }

    @MainActor @preconcurrency public required dynamic init?(coder: NSCoder) { fatalError("not used") }

    func point(_ sender: NSDraggingInfo) -> CGPoint {
        if let o = locationOverride { return o(sender) }
        let p = convert(sender.draggingLocation, from: nil)
        return CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
    }

    private func track(_ sender: NSDraggingInfo) {
        MainActor.assumeIsolated {
            drag.targetRowID = drag.row(at: point(sender))
            drag.optionHeld = modifierProvider().contains(.option)
        }
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard PasteboardReader.canAccept(sender.draggingPasteboard) else {
            DragLog.event("popover draggingEntered", sender.draggingPasteboard, result: "refused")
            return []
        }
        DragLog.event("popover draggingEntered", sender.draggingPasteboard, result: "copy")
        onDragEntered?()
        track(sender)
        return .copy
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        track(sender)
        return PasteboardReader.canAccept(sender.draggingPasteboard) ? .copy : []
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        DragLog.event("popover draggingExited", sender?.draggingPasteboard)
        MainActor.assumeIsolated {
            drag.targetRowID = nil
            drag.optionHeld = false
        }
        onDragExited?()
    }

    public override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let items = PasteboardReader.dropItems(from: sender.draggingPasteboard)
        guard !items.isEmpty else {
            DragLog.event("popover performDragOperation", sender.draggingPasteboard, result: "empty")
            return false
        }
        return MainActor.assumeIsolated {
            let option = modifierProvider().contains(.option)
            let id = drag.row(at: point(sender))
            drag.targetRowID = nil
            drag.optionHeld = false
            if let id, let row = model.list.row(id: id) {
                DragLog.event("popover performDragOperation", sender.draggingPasteboard, result: option ? "row-option" : "row-default")
                Task { @MainActor in await model.drop(items, on: row, optionHeld: option) }
                return true
            }
            DragLog.event("popover performDragOperation", sender.draggingPasteboard, result: "pending")
            // not on a row: the content waits for a session
            return model.drop(items) == nil
        }
    }
}
