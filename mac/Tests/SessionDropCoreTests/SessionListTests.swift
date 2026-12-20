import XCTest
@testable import SessionDropCore

@MainActor
final class SessionListTests: SessionDropTestCase {
    private var t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func s(_ key: String, _ name: String, project: String = "", cwd: String = "/home/u/x", mode: String = "interactive",
                   started: String = "2026-12-19T08:00:00Z", state: String = "idle") -> Session {
        Session(key: key, name: name, cwd: cwd, project: project.isEmpty ? name : project, startedAt: started, mode: mode,
                state: state, tmux: TmuxTarget(session: name, window: "1", pane: "%1"), deliver: ["tmux", "socket"])
    }

    private func model(_ machines: [(String, [Session])], status: MachineStatus = .connected) -> SessionListModel {
        let m = SessionListModel(clock: { Date(timeIntervalSince1970: 1_800_000_000) })
        m.setMachines(machines.map(\.0))
        for (n, ss) in machines {
            m.setSessions(n, ss, at: t0)
            m.update(n) { $0.status = status }
        }
        return m
    }

    func testGroupsByMachineInSettingsOrder() {
        let m = model([("devbox", [s("a", "webshop")]), ("buildmac", [s("b", "sessiondrop")])])
        XCTAssertEqual(m.groups.map(\.name), ["devbox", "buildmac"])
        XCTAssertEqual(m.groups[0].rows.map(\.session.key), ["a"])
        XCTAssertEqual(m.groups[1].rows.map(\.session.key), ["b"])
    }

    func testLastUsedFirstThenNewestStart() {
        let m = model([("devbox", [s("old", "a", started: "2026-12-19T07:00:00Z"),
                                    s("new", "b", started: "2026-12-19T09:00:00Z"),
                                    s("mid", "c", started: "2026-12-19T08:00:00Z")])])
        XCTAssertEqual(m.groups[0].rows.map(\.session.key), ["new", "mid", "old"])
        m.usage.touch("devbox", "old", at: t0.addingTimeInterval(10))
        XCTAssertEqual(m.groups[0].rows.map(\.session.key), ["old", "new", "mid"])
        m.usage.touch("devbox", "mid", at: t0.addingTimeInterval(20))
        XCTAssertEqual(m.groups[0].rows.map(\.session.key), ["mid", "old", "new"])
    }

    func testBackgroundSessionsAreCollapsedWithCount() {
        let m = model([("devbox", [s("a", "webshop"), s("h1", "agent-1", mode: "headless"), s("h2", "agent-2", mode: "headless")])])
        let g = m.groups[0]
        XCTAssertEqual(g.rows.map(\.session.key), ["a"])
        XCTAssertEqual(g.backgroundTitle, "Фонови (2)")
        XCTAssertFalse(g.backgroundExpanded)
        XCTAssertEqual(g.allRows.map(\.session.key), ["a"])
        m.toggleBackground("devbox")
        XCTAssertEqual(m.groups[0].allRows.first?.session.key, "a")
        XCTAssertEqual(Set(m.groups[0].allRows.map(\.session.key)), ["a", "h1", "h2"])
        XCTAssertTrue(m.groups[0].backgroundExpanded)
    }

    func testBackgroundExpandedStateIsPerMachine() {
        let m = model([("devbox", [s("h1", "x", mode: "headless")]), ("buildmac", [s("h2", "y", mode: "headless")])])
        m.toggleBackground("devbox")
        XCTAssertTrue(m.groups[0].backgroundExpanded)
        XCTAssertFalse(m.groups[1].backgroundExpanded)
    }

    func testSearchOpensBackgroundGroupOnlyWhileItMatches() {
        let m = model([("devbox", [s("a", "webshop"), s("h1", "worker-x", mode: "headless")])])
        m.query = "worker"
        XCTAssertTrue(m.groups[0].backgroundExpanded)
        XCTAssertEqual(m.groups[0].rows.count, 0)
        XCTAssertEqual(m.visibleRows.map(\.session.key), ["h1"])
        m.query = "webshop"
        XCTAssertFalse(m.groups[0].backgroundExpanded)
        m.query = ""
        XCTAssertFalse(m.groups[0].backgroundExpanded)
    }

    func testSearchIgnoresCaseAndDiacriticsAndMatchesProjectCwdAndMachine() {
        let m = model([("devbox", [s("a", "Борса", project: "Proekt", cwd: "/home/dev/src/Café"), s("b", "sessiondrop")]), ("buildmac", [s("c", "other")])])
        m.query = "БОРСА"
        XCTAssertEqual(m.visibleRows.map(\.session.key), ["a"])
        m.query = "proekt"
        XCTAssertEqual(m.visibleRows.map(\.session.key), ["a"])
        m.query = "cafe"
        XCTAssertEqual(m.visibleRows.map(\.session.key), ["a"])
        m.query = "buildmac"
        XCTAssertEqual(m.visibleRows.map(\.session.key), ["c"])
        m.query = "devbox"
        XCTAssertEqual(Set(m.visibleRows.map(\.session.key)), ["a", "b"])
    }

    func testEnterTargetsFirstResultAndSearchResetsSelection() {
        let m = model([("devbox", [s("a", "webshop", started: "2026-12-19T09:00:00Z"), s("b", "sessiondrop", started: "2026-12-19T08:00:00Z")])])
        XCTAssertEqual(m.firstResult?.session.key, "a")
        m.moveSelection(1)
        XCTAssertEqual(m.selectedRow?.session.key, "b")
        m.query = "sessiond"
        XCTAssertEqual(m.selectedRow?.session.key, "b")
        XCTAssertEqual(m.firstResult?.session.key, "b")
        m.query = ""
        XCTAssertNil(m.selectedID)
        XCTAssertEqual(m.selectedRow?.session.key, "a")
    }

    func testArrowsClampAtTheEnds() {
        let m = model([("devbox", [s("a", "x", started: "2026-12-19T09:00:00Z"), s("b", "y", started: "2026-12-19T08:00:00Z")])])
        m.moveSelection(-1)
        XCTAssertEqual(m.selectedRow?.session.key, "a")
        m.moveSelection(1); m.moveSelection(1); m.moveSelection(1)
        XCTAssertEqual(m.selectedRow?.session.key, "b")
    }

    func testShortcutsNumberVisibleRowsAcrossMachinesAndStopAtNine() {
        var many: [Session] = []
        for i in 0..<7 { many.append(s("f\(i)", "f\(i)", started: "2026-12-19T0\(i):00:00Z")) }
        let m = model([("devbox", many), ("buildmac", [s("j1", "j1"), s("j2", "j2"), s("j3", "j3")])])
        let rows = m.visibleRows
        XCTAssertEqual(rows.count, 10)
        XCTAssertEqual(rows.map(\.shortcut), [1, 2, 3, 4, 5, 6, 7, 8, 9, nil])
        XCTAssertEqual(m.row(shortcut: 8)?.machine, "buildmac")
        XCTAssertEqual(m.row(shortcut: 1)?.machine, "devbox")
        XCTAssertNil(m.row(shortcut: 0))
    }

    func testCollapsedBackgroundRowsHaveNoNumberExpandedOnesDo() {
        let m = model([("devbox", [s("a", "webshop"), s("h1", "bg1", mode: "headless")])])
        XCTAssertNil(m.groups[0].background[0].shortcut)
        XCTAssertNil(m.row(shortcut: 2))
        m.toggleBackground("devbox")
        XCTAssertEqual(m.row(shortcut: 2)?.session.key, "h1")
    }

    func testRowStateComesFromTheSession() {
        let m = model([("devbox", [s("a", "webshop", state: "busy")])])
        XCTAssertEqual(m.groups[0].rows[0].stateText, "Заета")
    }

    // empty states and machine states (design §4)

    func testNoMachines() {
        let m = SessionListModel()
        XCTAssertEqual(m.emptyState, .noMachines)
        XCTAssertTrue(m.groups.isEmpty)
    }

    func testConnectingWithoutCache() {
        let m = SessionListModel()
        m.setMachines(["devbox"])
        XCTAssertEqual(m.groups[0].message, "Свързване…")
        XCTAssertFalse(m.groups[0].showRetry)
    }

    func testOfflineWithoutCacheShowsReasonAndRetry() {
        let m = SessionListModel()
        m.setMachines(["buildmac"])
        m.update("buildmac") { $0.status = .offline(reason: "Връзката изтече") }
        XCTAssertEqual(m.groups[0].message, "Няма връзка: Връзката изтече")
        XCTAssertTrue(m.groups[0].showRetry)
        XCTAssertNil(m.groups[0].staleText)
    }

    func testOfflineWithCacheKeepsRowsAndShowsAge() {
        let m = model([("buildmac", [s("a", "sessiondrop")])], status: .offline(reason: "x"))
        m.now = t0.addingTimeInterval(3 * 60)
        let g = m.groups[0]
        XCTAssertEqual(g.rows.count, 1)
        XCTAssertEqual(g.staleText, "последно обновено преди 3 мин")
        XCTAssertTrue(g.showRetry)
        XCTAssertNil(g.message)
    }

    func testHelperStatesMessages() {
        let m = SessionListModel()
        m.setMachines(["a", "b", "c", "d"])
        m.update("a") { $0.status = .noHelper }
        m.update("b") { $0.status = .helperOld(version: "v0.0.9") }
        m.update("c") { $0.status = .installing }
        m.update("d") { $0.status = .setupQuestion }
        XCTAssertEqual(m.groups.map(\.message), ["На a няма sessiondrop", "На b sessiondrop е стар (v0.0.9)", "Инсталиране на sessiondrop…",
                                                 "Да се изпълни ли sessiondrop setup на d?"])
    }

    func testConnectedWithoutSessions() {
        let m = model([("devbox", [])])
        XCTAssertEqual(m.groups[0].message, "Няма активни сесии")
    }

    func testSearchWithoutHitsIsNoMatchesAndHidesQuietMachinesButKeepsProblemMachines() {
        let m = model([("devbox", [s("a", "webshop")]), ("empty", [])])
        m.setMachines(["devbox", "empty", "down"])
        m.update("down") { $0.status = .offline(reason: "r") }
        m.query = "zzz"
        XCTAssertEqual(m.groups.map(\.name), ["down"])
        XCTAssertEqual(m.emptyState, .none)
        m.update("down") { $0.status = .connected }
        XCTAssertEqual(m.emptyState, .noMatches)
    }

    func testMixedMachinesLikeTheDesignScreenshot() {
        let m = SessionListModel()
        m.setMachines(["devbox", "buildmac", "worker-01"])
        m.setSessions("devbox", [s("a", "webshop")], at: t0)
        m.update("devbox") { $0.status = .connected }
        m.update("buildmac") { $0.status = .offline(reason: "Хостът не е намерен") }
        m.setSessions("worker-01", [], at: t0)
        m.update("worker-01") { $0.status = .connected }
        XCTAssertEqual(m.groups.map(\.message), [nil, "Няма връзка: Хостът не е намерен", "Няма активни сесии"])
    }

    func testUsageStoreForgetsKeysNotSeenFor14Days() {
        let u = MemoryUsageStore()
        u.markSeen([("devbox", "old")], at: t0)
        u.touch("devbox", "old", at: t0)
        u.markSeen([("devbox", "new")], at: t0.addingTimeInterval(15 * 86400))
        XCTAssertNil(u.lastUsed("devbox", "old"))
    }

    func testDefaultsUsageStorePersists() {
        let suite = "sessiondrop-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        DefaultsUsageStore(defaults: d).touch("devbox", "k", at: t0)
        XCTAssertEqual(DefaultsUsageStore(defaults: d).lastUsed("devbox", "k"), t0)
    }
}
