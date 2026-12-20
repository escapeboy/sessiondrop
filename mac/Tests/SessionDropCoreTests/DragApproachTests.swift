#if canImport(CoreGraphics)
import CoreGraphics // CGRect/CGPoint members on macOS; Foundation has them on Linux
#endif
import Foundation
import XCTest
@testable import SessionDropCore

// ADR-0004: opening the popover when a drag nears the status item, and the ⌥ latch after the hotkey.

final class DragApproachTests: SessionDropTestCase {
    // a status item in a 24 pt menu bar at the top of a 1512x982 screen (y up)
    let icon = CGRect(x: 1200, y: 958, width: 28, height: 24)
    var below: CGPoint { CGPoint(x: 1214, y: 900) }     // in the zone, under the menu bar
    var far: CGPoint { CGPoint(x: 400, y: 500) }        // nowhere near the icon

    func testADragFromAnotherAppEnteringTheZoneOpens() {
        var d = DragApproach()
        d.mouseDown(changeCount: 7)
        XCTAssertEqual(d.sample(pointer: far, changeCount: 8, acceptable: true, icon: icon), .none)
        XCTAssertEqual(d.sample(pointer: below, changeCount: 8, acceptable: true, icon: icon), .open)
        // once per entry
        XCTAssertEqual(d.sample(pointer: below, changeCount: 8, acceptable: true, icon: icon), .none)
    }

    func testThePointerAlreadyAtTheIconOpensToo() {
        var d = DragApproach()
        d.mouseDown(changeCount: 1)
        XCTAssertEqual(d.sample(pointer: CGPoint(x: 1210, y: 970), changeCount: 2, acceptable: true, icon: icon), .open)
    }

    func testAMouseDragThatIsNotADragAndDropDoesNotOpen() {
        // e.g. selecting text or moving a window: the drag pasteboard did not change since the press
        var d = DragApproach()
        d.mouseDown(changeCount: 7)
        XCTAssertEqual(d.sample(pointer: below, changeCount: 7, acceptable: true, icon: icon), .none)
        XCTAssertEqual(d.mouseUp(), .none)
    }

    func testADragOfAnUnacceptedTypeDoesNotOpen() {
        var d = DragApproach()
        d.mouseDown(changeCount: 7)
        XCTAssertEqual(d.sample(pointer: below, changeCount: 8, acceptable: false, icon: icon), .none)
    }

    func testWithoutAPressOrWithoutAnIconNothingOpens() {
        var d = DragApproach()
        XCTAssertEqual(d.sample(pointer: below, changeCount: 8, acceptable: true, icon: icon), .none)
        d.mouseDown(changeCount: 7)
        XCTAssertEqual(d.sample(pointer: below, changeCount: 8, acceptable: true, icon: nil), .none)
    }

    func testLeavingTheZoneAndReleasing() {
        var d = DragApproach()
        d.mouseDown(changeCount: 7)
        XCTAssertEqual(d.sample(pointer: below, changeCount: 8, acceptable: true, icon: icon), .open)
        XCTAssertEqual(d.sample(pointer: far, changeCount: 8, acceptable: true, icon: icon), .left)
        XCTAssertEqual(d.mouseUp(), .ended)
        // the next press starts over
        XCTAssertEqual(d.sample(pointer: below, changeCount: 8, acceptable: true, icon: icon), .none)
    }

    func testTheZoneIsBelowAndAroundTheIcon() {
        let z = DragApproach.zone(around: icon)
        XCTAssertTrue(z.contains(below))
        XCTAssertTrue(z.contains(CGPoint(x: 1140, y: 858)))
        XCTAssertFalse(z.contains(CGPoint(x: 1214, y: 558)))
        XCTAssertFalse(z.contains(far))
    }
}

final class OptionLatchTests: SessionDropTestCase {
    func testOptionHeldFromTheHotkeyDoesNotCount() {
        var l = OptionLatch()
        l.engage(optionHeld: true)
        XCTAssertFalse(l.effective(optionHeld: true))
        XCTAssertFalse(l.effective(optionHeld: true))
    }

    func testReleasedOnceThenPressedAgainCounts() {
        var l = OptionLatch()
        l.engage(optionHeld: true)
        XCTAssertFalse(l.effective(optionHeld: true))
        XCTAssertFalse(l.effective(optionHeld: false))
        XCTAssertTrue(l.effective(optionHeld: true))
    }

    func testWithoutTheHotkeyOptionCountsAtOnce() {
        var l = OptionLatch()
        XCTAssertTrue(l.effective(optionHeld: true))
        l.engage(optionHeld: false)
        XCTAssertTrue(l.effective(optionHeld: true))
        l.engage(optionHeld: true)
        l.reset()
        XCTAssertTrue(l.effective(optionHeld: true))
    }
}
