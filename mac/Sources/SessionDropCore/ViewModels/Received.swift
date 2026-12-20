import Foundation
import Observation

// "Получени" (design §7): files the agents sent with `sessiondrop send`, grouped by session.

public struct ReceivedEntry: Codable, Identifiable, Equatable, Sendable {
    public enum Status: Codable, Equatable, Sendable {
        /// Announced, bigger than the auto-download limit: waits for "Свали".
        case pending
        case downloading
        case done
        case failed(String)
    }

    /// The outbox id. Only unique within one machine: `id` below adds the machine.
    public var itemID: String
    /// The machine whose connection announced the item (never the payload's own claim).
    public var machine: String
    public var sessionKey: String
    public var sessionName: String
    public var name: String
    public var size: Int64
    public var note: String?
    public var createdAt: Date
    public var localPath: String?
    public var status: Status
    public var seen: Bool
    /// The file is on disk without the quarantine attribute (set when it was received).
    public var warning: String? = nil

    public init(itemID: String, machine: String, sessionKey: String = "", sessionName: String, name: String, size: Int64,
                note: String? = nil, createdAt: Date, localPath: String? = nil, status: Status, seen: Bool = false,
                warning: String? = nil) {
        self.itemID = itemID
        self.machine = machine
        self.sessionKey = sessionKey
        self.sessionName = sessionName
        self.name = name
        self.size = size
        self.note = note
        self.createdAt = createdAt
        self.localPath = localPath
        self.status = status
        self.seen = seen
        self.warning = warning
    }

    /// Identity of the entry: (machine, outbox id).
    public var id: String { ReceivedEntry.key(machine, itemID) }
    public static func key(_ machine: String, _ itemID: String) -> String { "\(machine)/\(itemID)" }
    public var groupTitle: String { "\(sessionName.isEmpty ? tr("неизвестна сесия", "unknown session") : sessionName) · \(machine)" }
    public var canDragOut: Bool { status == .done && localPath != nil }
}

public struct ReceivedGroup: Identifiable, Equatable, Sendable {
    public var title: String
    public var entries: [ReceivedEntry]
    public var id: String { title }
}

public protocol ReceivedStore: Sendable {
    func load() -> [ReceivedEntry]
    func save(_ entries: [ReceivedEntry])
}

public final class MemoryReceivedStore: ReceivedStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [ReceivedEntry]
    public init(_ entries: [ReceivedEntry] = []) { self.entries = entries }
    public func load() -> [ReceivedEntry] { lock.withLock { entries } }
    public func save(_ e: [ReceivedEntry]) { lock.withLock { entries = e } }
}

/// JSON file in Application Support (the app's history of received files, 14 days).
public struct FileReceivedStore: ReceivedStore {
    public let url: URL
    public init(url: URL) { self.url = url }

    public func load() -> [ReceivedEntry] {
        guard let d = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([ReceivedEntry].self, from: d)) ?? []
    }

    public func save(_ entries: [ReceivedEntry]) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let d = try? enc.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: url, options: .atomic)
    }
}

@MainActor
@Observable
public final class ReceivedModel {
    /// Files up to this size download by themselves (spec §7, design §7).
    nonisolated public static let autoDownloadLimit: Int64 = 100 * 1000 * 1000
    nonisolated public static let retention: TimeInterval = 14 * 86400

    public private(set) var entries: [ReceivedEntry]
    @ObservationIgnored private let store: ReceivedStore
    @ObservationIgnored private let clock: @Sendable () -> Date

    public init(store: ReceivedStore = MemoryReceivedStore(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.clock = clock
        let now = clock()
        entries = store.load().filter { now.timeIntervalSince($0.createdAt) <= ReceivedModel.retention }
    }

    static func quarantineWarning(_ why: String) -> String {
        tr("Файлът не е маркиран като свален отвън (\(why))", "The file could not be marked as downloaded from outside (\(why))")
    }

    public static func shouldAutoDownload(size: Int64) -> Bool { size <= autoDownloadLimit }

    public var isEmpty: Bool { entries.isEmpty }
    public var unseenCount: Int { entries.filter { !$0.seen }.count }

    /// "Получени" or "Получени (2)".
    public var tabTitle: String { unseenCount > 0 ? tr("Получени (\(unseenCount))", "Received (\(unseenCount))") : tr("Получени", "Received") }

    /// Newest group first; inside a group newest item first (design §7).
    public var groups: [ReceivedGroup] {
        var by: [String: [ReceivedEntry]] = [:]
        for e in entries { by[e.groupTitle, default: []].append(e) }
        let groups = by.map { ReceivedGroup(title: $0.key, entries: $0.value.sorted { $0.createdAt > $1.createdAt }) }
        return groups.sorted { ($0.entries.first?.createdAt ?? .distantPast) > ($1.entries.first?.createdAt ?? .distantPast) }
    }

    public func entry(_ id: String) -> ReceivedEntry? { entries.first { $0.id == id } }

    private func mutate(_ id: String, _ f: (inout ReceivedEntry) -> Void) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        f(&entries[i])
        persist()
    }

    private func persist() { store.save(entries) }

    /// An item bigger than the limit is announced: it waits for the owner.
    public func announcePending(_ item: OutboxItem, machine: String) {
        guard entry(ReceivedEntry.key(machine, item.id)) == nil else { return }
        entries.append(ReceivedEntry(itemID: item.id, machine: machine,
                                     sessionKey: item.session, sessionName: item.sessionName, name: item.name,
                                     size: item.size, note: item.note, createdAt: Self.date(item.createdAt, clock()),
                                     status: .pending))
        persist()
    }

    /// A file written by the receiver. A repeat of an id already shown changes nothing.
    public func didReceive(_ f: ReceivedFile) {
        let key = ReceivedEntry.key(f.machine, f.id)
        if f.duplicate, entry(key)?.status == .done { return }
        if entry(key) != nil {
            mutate(key) {
                $0.localPath = f.path
                $0.status = .done
                $0.warning = f.quarantineError.map(ReceivedModel.quarantineWarning)
            }
            return
        }
        entries.append(ReceivedEntry(itemID: f.id, machine: f.machine, sessionName: f.session, name: f.name, size: f.size,
                                     note: f.note, createdAt: clock(), localPath: f.path, status: .done,
                                     warning: f.quarantineError.map(ReceivedModel.quarantineWarning)))
        persist()
    }

    public func startDownload(_ id: String) { mutate(id) { $0.status = .downloading } }
    public func fail(_ id: String, _ reason: String) { mutate(id) { $0.status = .failed(reason) } }

    /// Opening the tab marks everything as seen.
    public func markAllSeen() {
        guard entries.contains(where: { !$0.seen }) else { return }
        for i in entries.indices { entries[i].seen = true }
        persist()
    }

    public func prune() {
        let now = clock()
        let kept = entries.filter { now.timeIntervalSince($0.createdAt) <= ReceivedModel.retention }
        if kept.count != entries.count {
            entries = kept
            persist()
        }
    }

    static func date(_ iso: String, _ fallback: Date) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: iso) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: iso) ?? fallback
    }
}

/// Notification text (design §7): grouped when several files arrive within five seconds.
public struct ReceivedNotice: Equatable, Sendable {
    public var title: String
    public var body: String
    public var files: [String]

    public static func make(_ files: [ReceivedFile], session: String) -> ReceivedNotice {
        let s = session.isEmpty ? tr("неизвестна сесия", "unknown session") : session
        if files.count == 1, let f = files.first {
            var body = "\(f.name) (\(SizeText.format(f.size)))"
            if let n = f.note, !n.isEmpty { body += "\n\(n)" }
            return ReceivedNotice(title: tr("Получен файл от \(s)", "File received from \(s)"), body: body, files: [f.path])
        }
        let body = files.map { "\($0.name) (\(SizeText.format($0.size)))" }.joined(separator: "\n")
        return ReceivedNotice(title: tr("Получени \(files.count) файла от \(s)", "\(files.count) files received from \(s)"), body: body, files: files.map(\.path))
    }
}

/// Collects received files and releases them as one batch per session after a quiet window.
public final class NoticeBatcher: @unchecked Sendable {
    public static let window: TimeInterval = 5
    private let lock = NSLock()
    private var batches: [String: [ReceivedFile]] = [:]
    private var firstAt: [String: Date] = [:]

    public init() {}

    public func add(_ f: ReceivedFile, at: Date) {
        lock.withLock {
            batches[f.session, default: []].append(f)
            if firstAt[f.session] == nil { firstAt[f.session] = at }
        }
    }

    /// Batches whose first file is at least `window` old.
    public func due(at: Date) -> [ReceivedNotice] {
        lock.withLock {
            var out: [ReceivedNotice] = []
            for (s, t) in firstAt where at.timeIntervalSince(t) >= NoticeBatcher.window {
                if let fs = batches[s] { out.append(ReceivedNotice.make(fs, session: s)) }
                batches[s] = nil
                firstAt[s] = nil
            }
            return out
        }
    }
}
