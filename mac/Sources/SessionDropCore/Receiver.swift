import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

public struct ReceivedFile: Codable, Sendable, Equatable {
    public var id: String
    /// Local path; for a duplicate, the path written the first time.
    public var path: String
    public var size: Int64
    public var sha256: String
    public var machine: String
    public var session: String
    public var name: String
    public var note: String?
    /// The id was already received in this run: nothing written, only acked again.
    public var duplicate: Bool
    /// Setting the quarantine attribute failed: the file is in place without it (shown to the owner).
    public var quarantineError: String? = nil
}

/// Back channel on the client (spec §7): fetch → sha256 → atomic write → ack. Delivery is at
/// least once; an id already received is acked again but not written twice.
public actor Receiver {
    public let root: URL
    private let helper: HelperClient
    private var received: [String: ReceivedFile] = [:]
    private var order: [String] = []
    private let ledger: URL?
    /// Upper bound for any fetch (the auto-download limit); nil = only the item's own size.
    private let sizeCap: Int64?
    private let quarantine: (any QuarantineApplying)?
    /// Ids kept in the ledger (newest); older ones are dropped. The helper forgets acked items
    /// after 14 days, so a re-announce of anything older than this is not expected.
    static let ledgerLimit = 5000

    /// - Parameter ledger: JSON file that keeps the received ids across restarts, so an item whose
    ///   ack was lost is not written again by the next run. nil keeps them in memory only.
    /// - Parameter quarantine: applied to the partial file after the checksum matched and before it is
    ///   linked into its final place, so the file is never there without it.
    public init(root: URL, helper: HelperClient, ledger: URL? = nil, sizeCap: Int64? = nil,
                quarantine: (any QuarantineApplying)? = nil) {
        self.sizeCap = sizeCap
        self.quarantine = quarantine
        self.root = root
        self.helper = helper
        self.ledger = ledger
        if let ledger, let data = try? Data(contentsOf: ledger),
           let list = try? JSONDecoder().decode([ReceivedFile].self, from: data) {
            for r in list.suffix(Receiver.ledgerLimit) {
                received[r.id] = r
                order.append(r.id)
            }
        }
    }

    private func remember(_ r: ReceivedFile) throws {
        received[r.id] = r
        order.append(r.id)
        if order.count > Receiver.ledgerLimit {
            for id in order.prefix(order.count - Receiver.ledgerLimit) { received[id] = nil }
            order.removeFirst(order.count - Receiver.ledgerLimit)
        }
        guard let ledger else { return }
        let dir = ledger.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // write a new private file next to the ledger, then rename it over (atomic)
        let tmpDir = try PrivateTemp.makeDirectory(in: dir, prefix: ".ledger-")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let tmp = tmpDir.appendingPathComponent("received.json")
        try PrivateTemp.write(try JSONEncoder().encode(order.compactMap { received[$0] }), to: tmp)
        guard rename(tmp.path, ledger.path) == 0 else {
            throw SessionDropError.local("cannot write \(ledger.path): errno \(errno)")
        }
    }

    /// `maxSize` overrides the cap for one call (a manual download of a big item): the file may be
    /// at most `min(item.size, maxSize ?? sizeCap)` bytes and must be exactly `item.size`.
    public func handle(_ item: OutboxItem, machine: String, maxSize: Int64? = nil) async throws -> ReceivedFile {
        if var done = received[item.id] {
            try await helper.ack(id: item.id)
            done.duplicate = true
            return done
        }
        let fm = FileManager.default
        let partDir = try PrivateTemp.makeDirectory(in: root, prefix: ".partial-")
        defer { try? fm.removeItem(at: partDir) }
        let part = partDir.appendingPathComponent(Receiver.component(item.id) + ".part")
        if let cap = maxSize ?? sizeCap, item.size > cap {
            throw SessionDropError.local(tr("файлът е по-голям от позволеното (\(item.size) B)", "the file is bigger than allowed (\(item.size) B)"))
        }
        try await helper.fetch(id: item.id, to: part, maxSize: item.size)
        let (sha, size) = try SHA256.hex(fileAt: part)
        guard sha == item.sha256.lowercased() else {
            throw SessionDropError.checksumMismatch(expected: item.sha256, actual: sha)
        }
        // The attribute lives on the inode, so it stays on the file when `place` links it under its name.
        var quarantineError: String?
        if let quarantine {
            do { try quarantine.apply(to: part) } catch { quarantineError = "\(error)" }
        }
        let dir = root.appendingPathComponent(Receiver.component(item.machine.isEmpty ? machine : item.machine))
            .appendingPathComponent(Receiver.component(item.sessionName.isEmpty ? "unknown" : item.sessionName))
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let final = try Receiver.place(part, in: dir, name: Receiver.component(item.name))
        let r = ReceivedFile(id: item.id, path: final.path, size: size, sha256: sha,
                             machine: item.machine.isEmpty ? machine : item.machine, session: item.sessionName,
                             name: item.name, note: item.note, duplicate: false, quarantineError: quarantineError)
        // remembered before the ack: if the ack is lost, the re-announced item is only acked again,
        // also after a restart (ledger)
        try remember(r)
        try await helper.ack(id: item.id)
        return r
    }

    /// Moves `part` into `dir` under `name`, or `name-1`, `name-2`… : never overwrites.
    static func place(_ part: URL, in dir: URL, name: String) throws -> URL {
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        for i in 0..<10_000 {
            let candidate = i == 0 ? name : (ext.isEmpty ? "\(stem)-\(i)" : "\(stem)-\(i).\(ext)")
            let target = dir.appendingPathComponent(candidate)
            // link(2) fails with EEXIST instead of replacing, unlike rename(2)
            if link(part.path, target.path) == 0 {
                return target
            }
            if errno != EEXIST {
                throw SessionDropError.local("cannot write \(target.path): errno \(errno)")
            }
        }
        throw SessionDropError.local("no free file name for \(name) in \(dir.path)")
    }

    /// A single safe path component: `[A-Za-z0-9._-]`, no leading dot, never empty.
    static func component(_ s: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-".unicodeScalars)
        var out = String(String.UnicodeScalarView(s.unicodeScalars.map { allowed.contains($0) ? $0 : "_" }))
        while out.hasPrefix(".") { out.removeFirst() }
        return out.isEmpty ? "_" : out
    }
}
