#if canImport(CoreGraphics)
import CoreGraphics // CGRect/CGPoint members on macOS; Foundation has them on Linux
#endif
import Foundation

/// Opens the popover while a drag from another app comes near the status item, before the pointer
/// reaches the top edge of the screen (ADR-0004). Pure decision logic: the app feeds it the
/// pointer, the change count of the drag pasteboard and whether that pasteboard holds a type the
/// app accepts; screen coordinates, y up (AppKit).
public struct DragApproach: Sendable {
    public enum Action: Equatable, Sendable {
        case none
        /// a drag entered the zone: open the popover as a drop target
        case open
        /// the drag left the zone without dropping
        case left
        /// the mouse button went up after a drag
        case ended
    }

    public static let sideMargin: CGFloat = 80
    public static let depth: CGFloat = 160

    /// Change count of the drag pasteboard when the button went down; nil while no button is down.
    private var baseline: Int?
    public private(set) var dragging = false
    public private(set) var inZone = false

    public init() {}

    /// The area around and below the status item where an incoming drag opens the popover.
    public static func zone(around icon: CGRect) -> CGRect {
        let x: CGFloat = icon.minX - sideMargin
        let y: CGFloat = icon.minY - depth
        let w: CGFloat = icon.width + sideMargin * 2
        let h: CGFloat = icon.height + depth
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// The left button went down in another app.
    public mutating func mouseDown(changeCount: Int) {
        baseline = changeCount
        dragging = false
        inZone = false
    }

    /// The pointer while the button is down. A drag and drop is in progress when the drag pasteboard
    /// changed after the press (a drag source writes it when the drag starts) and holds a type the
    /// app accepts; a plain mouse drag (selection, moving a window) leaves it unchanged.
    public mutating func sample(pointer: CGPoint, changeCount: Int, acceptable: Bool, icon: CGRect?) -> Action {
        guard let b = baseline, changeCount != b, acceptable, let icon else { return .none }
        dragging = true
        let now = Self.zone(around: icon).contains(pointer)
        defer { inZone = now }
        if now, !inZone { return .open }
        if !now, inZone { return .left }
        return .none
    }

    /// The left button went up.
    public mutating func mouseUp() -> Action {
        defer {
            baseline = nil
            dragging = false
            inZone = false
        }
        return dragging ? .ended : .none
    }
}

/// ⌥ is part of the default hotkey ⌃⌥⌘V and also turns "Постави" into "Изпрати" at a drop. When the
/// popover is opened by the hotkey with ⌥ held, ⌥ does not count until it has been released once.
public struct OptionLatch: Sendable {
    public private(set) var latched = false

    public init() {}

    /// The popover was opened by the hotkey; `optionHeld` is ⌥ at that moment.
    public mutating func engage(optionHeld: Bool) { latched = optionHeld }

    /// Whether ⌥ counts now, given whether it is physically held. Seeing it up releases the latch.
    public mutating func effective(optionHeld: Bool) -> Bool {
        if latched {
            if !optionHeld { latched = false }
            return false
        }
        return optionHeld
    }

    public mutating func reset() { latched = false }
}
