import Foundation

/// Marks a received file as downloaded from outside (macOS: the `com.apple.quarantine` attribute).
/// A protocol so that the receiver can be tested on Linux with a fake.
public protocol QuarantineApplying: Sendable {
    func apply(to url: URL) throws
}

/// Limit on what one machine may put on this Mac by itself in one day. An item beyond it is not
/// downloaded: it waits for a click like the items above the size limit (spec §7).
public final class DownloadBudget: @unchecked Sendable {
    public static let dailyItemLimit = 200
    public static let dailyByteLimit: Int64 = 2_000_000_000

    private struct State: Codable {
        var day: String
        var items: [String: Int64]
    }

    private let lock = NSLock()
    private let file: URL?
    private let clock: @Sendable () -> Date
    private let maxItems: Int
    private let maxBytes: Int64
    private var state: State

    /// - Parameter file: keeps the day's count across restarts; nil = memory only.
    public init(file: URL? = nil, maxItems: Int = DownloadBudget.dailyItemLimit,
                maxBytes: Int64 = DownloadBudget.dailyByteLimit, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file
        self.clock = clock
        self.maxItems = maxItems
        self.maxBytes = maxBytes
        let today = DownloadBudget.dayKey(clock())
        if let file, let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(State.self, from: d), s.day == today {
            state = s
        } else {
            state = State(day: today, items: [:])
        }
    }

    static func dayKey(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    /// True when the item may download by itself today, and it is counted. An id that was already
    /// admitted today (the helper announces it again after a failure) costs nothing more.
    public func admit(id: String, size: Int64) -> Bool {
        lock.withLock {
            let today = DownloadBudget.dayKey(clock())
            if state.day != today { state = State(day: today, items: [:]) }
            if state.items[id] != nil { return true }
            let bytes = state.items.values.reduce(0, +)
            guard state.items.count < maxItems, bytes + size <= maxBytes else { return false }
            state.items[id] = size
            save()
            return true
        }
    }

    private func save() {
        guard let file, let d = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: file, options: .atomic)
    }
}
