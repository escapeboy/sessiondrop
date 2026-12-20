import Foundation

// Everything the app needs from one machine, built on the phase-2 pieces: transport, helper
// client, receiver, connection (watch + reconnect), bootstrap.

public struct HelperOutdated: Error, CustomStringConvertible, Sendable {
    public var version: String
    public var description: String { "helper outdated: \(version)" }
}

/// Keeps outbox items bigger than the auto-download limit away from the `Receiver` that
/// `MachineConnection` calls for every item: they are reported to `onLarge` and wait for "Свали".
///
/// The payload's `machine` is not trusted: every item is relabelled with the machine of the
/// connection it came in on, and its declared size is recorded for the fetch size check.
struct GatedTransport: Transport {
    let base: any Transport
    let limit: Int64
    let machine: String
    let registry: ItemRegistry
    let onLarge: @Sendable ([OutboxItem]) -> Void
    /// Items that pass the size limit but not the daily budget wait for a click as well.
    var budget: DownloadBudget? = nil

    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        try await base.run(commandLine, input: input, output: output)
    }

    func stream(_ commandLine: String) throws -> LineStream {
        let inner = try base.stream(commandLine)
        let (stream, cont) = AsyncThrowingStream<String, Error>.makeStream()
        let limit = limit, onLarge = onLarge, machine = machine, registry = registry, budget = budget
        let task = Task {
            do {
                for try await line in inner.lines {
                    guard let d = line.data(using: .utf8), var e = try? JSONDecoder().decode(Event.self, from: d),
                          e.type == "outbox" else {
                        cont.yield(line)
                        continue
                    }
                    // an event that names an id twice is not trusted at all
                    if Set(e.items.map(\.id)).count != e.items.count { continue }
                    for i in e.items.indices { e.items[i].machine = machine }
                    e.items = e.items.filter { registry.admit($0) }
                    if e.items.isEmpty { continue }
                    let large = e.items.filter { $0.size > limit || budget?.admit(id: $0.id, size: $0.size) == false }
                    if !large.isEmpty { onLarge(large) }
                    let waiting = Set(large.map(\.id))
                    e.items.removeAll { waiting.contains($0.id) }
                    if e.items.isEmpty { continue }
                    if let out = try? JSONEncoder().encode(e) { cont.yield(String(decoding: out, as: UTF8.self)) }
                }
                cont.finish()
            } catch {
                cont.finish(throwing: error)
            }
        }
        cont.onTermination = { _ in
            task.cancel()
            inner.cancel()
        }
        return LineStream(lines: stream, cancel: { inner.cancel() })
    }
}

/// Tells the model which file is being uploaded (`recv`), for "Качване 2 от 5: име.ext, 42 %".
struct ObservingTransport: Transport {
    let base: any Transport
    /// (file name, size) when an upload starts, nil when one has ended.
    let onUpload: @Sendable ((name: String, size: Int64)?) -> Void

    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        let w = ShellWords.split(commandLine)
        guard let i = w.firstIndex(where: { $0.hasSuffix("sessiondrop") }), i + 1 < w.count, w[i + 1] == "recv" else {
            return try await base.run(commandLine, input: input, output: output)
        }
        func opt(_ o: String) -> String? { w.firstIndex(of: o).flatMap { $0 + 1 < w.count ? w[$0 + 1] : nil } }
        onUpload((opt("--name") ?? "", Int64(opt("--size") ?? "") ?? 0))
        defer { onUpload(nil) }
        return try await base.run(commandLine, input: input, output: output)
    }

    func stream(_ commandLine: String) throws -> LineStream { try base.stream(commandLine) }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    func set() { lock.withLock { v = true } }
    var isSet: Bool { lock.withLock { v } }
}

/// What this machine first declared for each outbox id. An id announced again with another size
/// or checksum is a re-declaration and is ignored: the cap for a fetch comes from the item being
/// processed, and that item is always the first declaration.
final class ItemRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var declared: [String: (size: Int64, sha: String)] = [:]

    /// True when `item` may be processed (a new id, or the same declaration again).
    func admit(_ item: OutboxItem) -> Bool {
        lock.withLock {
            if let d = declared[item.id] { return d.size == item.size && d.sha == item.sha256 }
            declared[item.id] = (item.size, item.sha256)
            return true
        }
    }
}

/// `sessiondrop fetch` that honours a size: the transfer is stopped as soon as more bytes than `maxSize`
/// are in the file, and a file whose final size differs is rejected (before the receiver looks at
/// the sha256). The partial file is deleted. An agent on the machine cannot make the client store
/// more than the item it is processing declared, which is at most the auto-download limit.
enum SizeLimitedFetch {
    static func run(_ transport: any Transport, _ commandLine: String, to url: URL, maxSize limit: Int64,
                    pollInterval: UInt64 = 20_000_000) async throws -> ProcessResult {
        @Sendable func fileSize() -> Int64 {
            ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        let exceeded = Flag()
        let run = Task { try await transport.run(commandLine, input: .none, output: .file(url)) }
        let watcher = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollInterval)
                if fileSize() > limit {
                    exceeded.set()
                    run.cancel()
                    return
                }
            }
        }
        let result: ProcessResult
        do {
            result = try await withTaskCancellationHandler { try await run.value } onCancel: { run.cancel() }
        } catch {
            watcher.cancel()
            try? FileManager.default.removeItem(at: url)
            if exceeded.isSet { throw SessionDropError.local(tr("файлът е по-голям от обявения размер (\(limit) B)", "the file is bigger than the announced size (\(limit) B)")) }
            throw error
        }
        watcher.cancel()
        let got = fileSize()
        if exceeded.isSet || got > limit {
            try? FileManager.default.removeItem(at: url)
            throw SessionDropError.local(tr("файлът е по-голям от обявения размер (\(limit) B)", "the file is bigger than the announced size (\(limit) B)"))
        }
        if result.status == 0, got != limit {
            try? FileManager.default.removeItem(at: url)
            throw SessionDropError.local(tr("размерът не съвпада: обявени \(limit) B, получени \(got) B", "size mismatch: announced \(limit) B, received \(got) B"))
        }
        return result
    }
}

public final class MachineBackend: @unchecked Sendable {
    public let name: String
    public let transport: any Transport
    public let location: HelperLocation
    public let bundle: HelperBundle?
    public let receiver: Receiver
    /// Plain helper client (uploads, deliveries, fetches).
    public let helper: HelperClient
    let registry = ItemRegistry()
    let budget: DownloadBudget

    public init(name: String, transport: any Transport, location: HelperLocation = HelperLocation(),
                bundle: HelperBundle?, receiveRoot: URL, ledger: URL?, quarantine: (any QuarantineApplying)? = nil,
                budget: DownloadBudget? = nil) {
        self.name = name
        self.transport = transport
        self.location = location
        self.bundle = bundle
        helper = HelperClient(transport: transport, location: location)
        // the receiver fetches through the size check
        self.budget = budget ?? DownloadBudget(file: ledger.map {
            $0.deletingLastPathComponent().appendingPathComponent($0.deletingPathExtension().lastPathComponent + "-budget.json")
        })
        receiver = Receiver(root: receiveRoot, helper: helper, ledger: ledger, sizeCap: ReceivedModel.autoDownloadLimit,
                            quarantine: quarantine)
    }

    /// A new connection (watch loop). Called again for every retry.
    public func makeConnection(onLarge: @escaping @Sendable ([OutboxItem]) -> Void) -> MachineConnection {
        let gated = HelperClient(transport: GatedTransport(base: transport, limit: ReceivedModel.autoDownloadLimit,
                                                            machine: name, registry: registry, onLarge: onLarge, budget: budget), location: location)
        let probe = helper, bundle = bundle
        return MachineConnection(name: name, helper: gated, receiver: receiver, prepare: {
            let v = try await probe.version()
            if let bundle, v.protocol != sessiondropProtocolVersion
                || HelperVersionOrder.needsUpdate(remote: v.helper, bundled: bundle.version) {
                throw HelperOutdated(version: v.helper)
            }
        })
    }

    /// A helper client whose uploads are reported to `onUpload`.
    public func observedHelper(onUpload: @escaping @Sendable ((name: String, size: Int64)?) -> Void) -> HelperClient {
        HelperClient(transport: ObservingTransport(base: transport, onUpload: onUpload), location: location)
    }

    /// Uploads the bundled helper (design §4 "Инсталирай" / "Обнови").
    public func install() async throws -> BootstrapResult {
        guard let bundle else { throw SessionDropError.bootstrap(tr("в приложението няма вграден sessiondrop", "the app has no bundled sessiondrop")) }
        return try await Bootstrapper(transport: transport, location: location, bundle: bundle).ensure()
    }

    /// `sessiondrop setup` on the machine (after the owner said "Изпълни").
    public func runSetup() async throws {
        _ = try await helper.call(["setup"])
    }

    /// Downloads one waiting item (the "Свали" button). The item is taken as announced by this
    /// machine whatever its `machine` field says, and no more than its declared size is accepted.
    public func download(_ item: OutboxItem) async throws -> ReceivedFile {
        var item = item
        item.machine = name
        return try await receiver.handle(item, machine: name, maxSize: item.size)
    }
}

/// Wiring for the real app and for `--replay`.
public enum MachineBackends {
    public static func ssh(name: String, receiveRoot: URL, ledgerDir: URL, bundle: HelperBundle?,
                           config: SSHConfig? = nil, quarantine: (any QuarantineApplying)? = nil) -> MachineBackend {
        MachineBackend(name: name, transport: SSHTransport(config: config ?? SSHConfig(host: name)), bundle: bundle,
                       receiveRoot: receiveRoot, ledger: ledgerDir.appendingPathComponent("received-\(name).json"),
                       quarantine: quarantine)
    }

    public static func replay(name: String, fixture: ReplayFixture, receiveRoot: URL, ledgerDir: URL?) -> MachineBackend {
        MachineBackend(name: name, transport: ReplayTransport(fixture: fixture), bundle: nil, receiveRoot: receiveRoot,
                       ledger: ledgerDir?.appendingPathComponent("received-\(name).json"))
    }
}
