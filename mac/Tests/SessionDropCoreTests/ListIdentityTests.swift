import XCTest
@testable import SessionDropCore

/// ⌘N numbers and the selection belong to one row each (review of the screenshots, 03 and 04).
@MainActor
final class ListIdentityTests: SessionDropTestCase {
    private func s(_ key: String, _ name: String, state: String = "idle", mode: String = "interactive") -> Session {
        Session(key: key, name: name, cwd: "/x", project: name, startedAt: "2026-12-19T08:00:00Z", mode: mode, state: state,
                deliver: ["tmux", "socket"])
    }

    private func model(_ sessions: [Session]) -> SessionListModel {
        let m = SessionListModel()
        m.setMachines(["host-1"])
        m.setSessions("host-1", sessions, at: Date())
        m.update("host-1") { $0.status = .connected }
        return m
    }

    func testEveryVisibleRowHasItsOwnNumberAndId() {
        let m = model([s("a", "a"), s("b", "b"), s("c", "c", mode: "headless"), s("d", "d", mode: "headless")])
        m.toggleBackground("host-1")
        let rows = m.visibleRows
        XCTAssertEqual(rows.map(\.shortcut), [1, 2, 3, 4])
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        XCTAssertEqual(Set(rows.compactMap(\.shortcut)).count, rows.count)
    }

    func testSearchKeepsNumbersUniqueAndStartingAtOne() {
        let m = model([s("a", "webshop"), s("b", "sessiondrop"), s("c", "webshop-bg", mode: "headless")])
        m.query = "websh"
        XCTAssertEqual(m.visibleRows.map(\.session.key), ["a", "c"])
        XCTAssertEqual(m.visibleRows.map(\.shortcut), [1, 2])
    }

    func testTwoEntriesWithTheSameKeyCollapseToOneRow() {
        // one state of a session replaces the other: the list never carries a key twice
        let m = model([s("k", "x", state: "idle"), s("k", "x", state: "busy"), s("z", "z")])
        let rows = m.visibleRows
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.session.key == "k" }?.session.state, "busy")
        XCTAssertEqual(rows.map(\.shortcut), [1, 2])
    }

    func testOnlyOneRowIsSelected() {
        let m = model([s("a", "a"), s("b", "b"), s("c", "c")])
        m.selectFirst()
        for _ in 0..<2 {
            let selected = m.visibleRows.filter { $0.id == m.selectedRow?.id }
            XCTAssertEqual(selected.count, 1)
            m.moveSelection(1)
        }
        XCTAssertEqual(m.selectedRow?.session.key, "c")
        m.query = "b"
        XCTAssertEqual(m.visibleRows.filter { $0.id == m.selectedRow?.id }.count, 1)
        XCTAssertEqual(m.selectedRow?.session.key, "b")
    }

    func testSelectionOfAHiddenRowFallsBackToTheFirstResult() {
        let m = model([s("a", "a"), s("b", "b")])
        m.selectedID = "host-1/b"
        m.query = "a"
        XCTAssertEqual(m.selectedRow?.session.key, "a")
    }
}
