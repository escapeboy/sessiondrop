import Foundation
import Observation

// The session list (docs/design.md §1, §4, §5): grouping by machine, last used first,
// "Фонови (N)", search, selection, ⌘1–⌘9, per-machine states and empty states.

/// What the popover shows for a machine besides its sessions (design §4).
public enum MachineStatus: Equatable, Sendable {
    case connecting
    case connected
    /// No connection; `reason` is the short text for "Няма връзка: <причина>".
    case offline(reason: String)
    case noHelper
    case helperOld(version: String)
    case installing
    case setupQuestion
}

public struct MachineState: Equatable, Sendable {
    public var name: String
    public var status: MachineStatus
    public var sessions: [Session]
    /// When `sessions` last arrived (nil: no cache).
    public var updatedAt: Date?

    public init(name: String, status: MachineStatus = .connecting, sessions: [Session] = [], updatedAt: Date? = nil) {
        self.name = name
        self.status = status
        self.sessions = sessions
        self.updatedAt = updatedAt
    }
}

/// When a session was last used from the app; persisted by the app (UserDefaults).
public protocol UsageStore: AnyObject, Sendable {
    func lastUsed(_ machine: String, _ key: String) -> Date?
    func touch(_ machine: String, _ key: String, at: Date)
    /// Notes that these keys are visible now; forgets keys not seen for `retention` seconds.
    func markSeen(_ keys: [(machine: String, key: String)], at: Date)
}

public final class MemoryUsageStore: UsageStore, @unchecked Sendable {
    public static let retention: TimeInterval = 14 * 86400
    private let lock = NSLock()
    private var used: [String: Date] = [:]
    private var seen: [String: Date] = [:]

    public init() {}

    public func lastUsed(_ machine: String, _ key: String) -> Date? { lock.withLock { used["\(machine)/\(key)"] } }

    public func touch(_ machine: String, _ key: String, at: Date) {
        lock.withLock { used["\(machine)/\(key)"] = at }
    }

    public func markSeen(_ keys: [(machine: String, key: String)], at: Date) {
        lock.withLock {
            for k in keys { seen["\(k.machine)/\(k.key)"] = at }
            for (id, t) in seen where at.timeIntervalSince(t) > MemoryUsageStore.retention {
                seen[id] = nil
                used[id] = nil
            }
        }
    }

    public var count: Int { lock.withLock { used.count } }
}

/// UserDefaults-backed store (UserDefaults works on Linux too, so this is tested there).
public final class DefaultsUsageStore: UsageStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()
    private let usedKey = "usage.lastUsed"
    private let seenKey = "usage.lastSeen"

    public init(defaults: UserDefaults) { self.defaults = defaults }

    private func read(_ k: String) -> [String: Double] { defaults.dictionary(forKey: k) as? [String: Double] ?? [:] }

    public func lastUsed(_ machine: String, _ key: String) -> Date? {
        lock.withLock { read(usedKey)["\(machine)/\(key)"].map { Date(timeIntervalSince1970: $0) } }
    }

    public func touch(_ machine: String, _ key: String, at: Date) {
        lock.withLock {
            var u = read(usedKey)
            u["\(machine)/\(key)"] = at.timeIntervalSince1970
            defaults.set(u, forKey: usedKey)
        }
    }

    public func markSeen(_ keys: [(machine: String, key: String)], at: Date) {
        lock.withLock {
            var u = read(usedKey), s = read(seenKey)
            for k in keys { s["\(k.machine)/\(k.key)"] = at.timeIntervalSince1970 }
            for (id, t) in s where at.timeIntervalSince1970 - t > MemoryUsageStore.retention {
                s[id] = nil
                u[id] = nil
            }
            defaults.set(s, forKey: seenKey)
            defaults.set(u, forKey: usedKey)
        }
    }
}

/// One machine block of the list as the view draws it.
public struct MachineGroup: Identifiable, Equatable, Sendable {
    public var name: String
    public var status: MachineStatus
    public var rows: [SessionRow]
    public var background: [SessionRow]
    public var backgroundExpanded: Bool
    /// "последно обновено преди N мин", only when disconnected with a cache.
    public var staleText: String?
    /// Single line under the header: "Свързване…", "Няма връзка: …", "Няма активни сесии", …
    public var message: String?
    public var showRetry: Bool

    public var id: String { name }
    public var backgroundTitle: String { tr("Фонови (\(background.count))", "Background (\(background.count))") }
    public var allRows: [SessionRow] { rows + (backgroundExpanded ? background : []) }
}

public enum EmptyState: Equatable, Sendable {
    case none
    case noMachines
    case noMatches
}

@MainActor
@Observable
public final class SessionListModel {
    public var machines: [MachineState] = []
    public var query = "" {
        didSet { if query != oldValue { selectedID = nil } }
    }
    public var selectedID: String?
    /// Expanded state of "Фонови" per machine (design §1).
    public var backgroundExpandedByMachine: [String: Bool] = [:]
    public var now: Date

    @ObservationIgnored public let usage: UsageStore
    @ObservationIgnored private let clock: @Sendable () -> Date

    public init(usage: UsageStore = MemoryUsageStore(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.usage = usage
        self.clock = clock
        self.now = clock()
    }

    // MARK: input

    public func machine(_ name: String) -> MachineState? { machines.first { $0.name == name } }

    public func setMachines(_ names: [String]) {
        var next: [MachineState] = []
        for n in names { next.append(machine(n) ?? MachineState(name: n)) }
        machines = next
    }

    public func update(_ name: String, _ change: (inout MachineState) -> Void) {
        guard let i = machines.firstIndex(where: { $0.name == name }) else { return }
        change(&machines[i])
    }

    public func setSessions(_ name: String, _ sessions: [Session], at: Date) {
        update(name) {
            $0.sessions = sessions
            $0.updatedAt = at
        }
        usage.markSeen(sessions.map { (name, $0.key) }, at: at)
    }

    // MARK: matching

    public static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Name, project, cwd and machine name, case and diacritics ignored (design §1.1).
    public static func matches(_ session: Session, machine: String, query: String) -> Bool {
        let q = fold(query.trimmingCharacters(in: .whitespaces))
        if q.isEmpty { return true }
        for field in [session.name, session.project, session.cwd, machine] where fold(field).contains(q) {
            return true
        }
        return false
    }

    var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// One entry per key, the last one wins (a key is the identity of a session: the list never
    /// shows two rows with the same ⌘N or selection).
    static func unique(_ sessions: [Session]) -> [Session] {
        var index: [String: Int] = [:]
        var out: [Session] = []
        for s in sessions {
            if let i = index[s.key] { out[i] = s } else { index[s.key] = out.count; out.append(s) }
        }
        return out
    }

    // MARK: ordering

    /// Last use from the app first; never used after that; ties by `startedAt` (newer first), then key.
    func ordered(_ sessions: [Session], machine: String) -> [Session] {
        sessions.sorted { a, b in
            let ua = usage.lastUsed(machine, a.key), ub = usage.lastUsed(machine, b.key)
            switch (ua, ub) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
            if a.startedAt != b.startedAt { return a.startedAt > b.startedAt }
            return a.key < b.key
        }
    }

    // MARK: output

    /// The groups in screen order, with ⌘N numbers assigned to the visible rows.
    public var groups: [MachineGroup] {
        var out: [MachineGroup] = []
        var number = 0
        func numbered(_ rows: [SessionRow]) -> [SessionRow] {
            rows.map { r in
                var r = r
                number += 1
                r.shortcut = number <= 9 ? number : nil
                return r
            }
        }
        for m in machines {
            let visible = SessionListModel.unique(m.sessions).filter { SessionListModel.matches($0, machine: m.name, query: query) }
            let interactive = ordered(visible.filter { $0.mode != "headless" }, machine: m.name)
            let headless = ordered(visible.filter { $0.mode == "headless" }, machine: m.name)
            let problem = m.status != .connected
            if searching && interactive.isEmpty && headless.isEmpty && !problem { continue }
            // a background session that matches the search opens the group while it matches
            let expanded = backgroundExpandedByMachine[m.name] == true || (searching && !headless.isEmpty)
            let rows = numbered(interactive.map { SessionRow(machine: m.name, session: $0) })
            let bg = headless.map { SessionRow(machine: m.name, session: $0) }
            let shownBg = expanded ? numbered(bg) : bg
            var g = MachineGroup(name: m.name, status: m.status, rows: rows, background: shownBg,
                                 backgroundExpanded: expanded, staleText: nil, message: nil, showRetry: false)
            switch m.status {
            case .connecting:
                g.message = m.sessions.isEmpty ? tr("Свързване…", "Connecting…") : nil
            case .connected:
                if m.sessions.isEmpty { g.message = tr("Няма активни сесии", "No active sessions") }
            case let .offline(reason):
                g.showRetry = true
                if m.updatedAt != nil {
                    g.staleText = m.updatedAt.map { AgeText.lastUpdated($0, now: now) }
                } else {
                    g.message = tr("Няма връзка: \(reason)", "No connection: \(reason)")
                }
            case .noHelper:
                g.message = tr("На \(m.name) няма sessiondrop", "sessiondrop is not installed on \(m.name)")
            case let .helperOld(v):
                g.message = tr("На \(m.name) sessiondrop е стар (\(v))", "sessiondrop on \(m.name) is outdated (\(v))")
            case .installing:
                g.message = tr("Инсталиране на sessiondrop…", "Installing sessiondrop…")
            case .setupQuestion:
                g.message = tr("Да се изпълни ли sessiondrop setup на \(m.name)?", "Run sessiondrop setup on \(m.name)?")
            }
            out.append(g)
        }
        return out
    }

    public var emptyState: EmptyState {
        if machines.isEmpty { return .noMachines }
        // machines with a problem or a connection in progress stay in `groups` while searching
        if searching && groups.isEmpty { return .noMatches }
        return .none
    }

    /// Visible rows in screen order, hidden ones excluded (a collapsed group has no numbers).
    public var visibleRows: [SessionRow] { groups.flatMap(\.allRows) }

    public func row(id: String) -> SessionRow? {
        groups.flatMap { $0.rows + $0.background }.first { $0.id == id }
    }

    /// ⌘N → row.
    public func row(shortcut n: Int) -> SessionRow? { visibleRows.first { $0.shortcut == n } }

    /// Enter in the search field: the selected row, by default the first result (design §5).
    public var firstResult: SessionRow? { visibleRows.first }

    public var selectedRow: SessionRow? {
        if let id = selectedID, let r = visibleRows.first(where: { $0.id == id }) { return r }
        return firstResult
    }

    public func selectFirst() { selectedID = firstResult?.id }

    public func moveSelection(_ delta: Int) {
        let rows = visibleRows
        guard !rows.isEmpty else { return }
        let cur = rows.firstIndex { $0.id == selectedRow?.id } ?? 0
        selectedID = rows[min(max(cur + delta, 0), rows.count - 1)].id
    }

    public func toggleBackground(_ machine: String) {
        backgroundExpandedByMachine[machine] = !(backgroundExpandedByMachine[machine] ?? false)
    }

    public func refreshClock() { now = clock() }

    public func touch(_ row: SessionRow) { usage.touch(row.machine, row.session.key, at: clock()) }
}
