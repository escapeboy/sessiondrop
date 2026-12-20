import XCTest
@testable import SessionDropCore

/// Answers `sessiondrop fetch` with `bytes` (optionally never finishing) and `sessiondrop ack`; counts fetches.
final class FetchStubTransport: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var _fetches: [String] = []
    private var _cancelled = false
    var bytes: Data
    /// After writing `bytes`, keep the transfer open until it is cancelled (an endless stream).
    var endless = false

    init(bytes: Data, endless: Bool = false) {
        self.bytes = bytes
        self.endless = endless
    }

    var fetches: [String] { lock.withLock { _fetches } }
    var cancelled: Bool { lock.withLock { _cancelled } }

    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        let w = ShellWords.split(commandLine)
        guard let i = w.firstIndex(where: { $0.hasSuffix("sessiondrop") }), i + 1 < w.count else {
            return ProcessResult(status: 127)
        }
        switch w[i + 1] {
        case "fetch":
            lock.withLock { _fetches.append(w[i + 2]) }
            if case let .file(u) = output { try bytes.write(to: u) }
            if endless {
                for _ in 0..<500 {
                    if Task.isCancelled {
                        lock.withLock { _cancelled = true }
                        return ProcessResult(status: 15, stderr: "terminated", signaled: true)
                    }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            return ProcessResult(status: 0)
        case "ack":
            return ProcessResult.ok("{\"v\":1,\"acked\":true}")
        default:
            return ProcessResult(status: 127)
        }
    }

    func stream(_ commandLine: String) throws -> LineStream { throw SessionDropError.local("no stream") }
}

private func item(_ id: String, size: Int64, data: Data, machine: String = "devbox") throws -> OutboxItem {
    let f = try tempDir("sha").appendingPathComponent("x")
    try data.write(to: f)
    return OutboxItem(id: id, session: "s1", sessionName: "webshop", machine: machine, name: "f.bin", size: size,
                      sha256: try SHA256.hex(fileAt: f).0, createdAt: "2026-12-19T14:00:00Z")
}

final class FetchSizeLimitTests: SessionDropTestCase {
    private func backend(_ stub: FetchStubTransport) throws -> (MachineBackend, URL) {
        let root = try tempDir("recvroot")
        return (MachineBackend(name: "devbox", transport: stub, bundle: nil, receiveRoot: root, ledger: nil), root)
    }

    private func files(in root: URL) -> [String] {
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        return (e?.allObjects as? [URL] ?? []).filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.map(\.path)
    }

    func testExactSizeIsAccepted() async throws {
        let data = Data("hello".utf8)
        let (b, root) = try backend(FetchStubTransport(bytes: data))
        let f = try await b.download(try item("a", size: 5, data: data))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: f.path)), data)
        XCTAssertEqual(files(in: root).count, 1)
    }

    func testMoreBytesThanDeclaredAreRejectedAndNothingIsKept() async throws {
        let sent = Data(repeating: 0x41, count: 5000)
        let (b, root) = try backend(FetchStubTransport(bytes: sent))
        do {
            _ = try await b.download(try item("a", size: 5, data: sent))
            XCTFail("expected a rejection")
        } catch {
            XCTAssertTrue("\(error)".contains("по-голям от обявения") || "\(error)".contains("размерът не съвпада"), "\(error)")
        }
        XCTAssertEqual(files(in: root), [])
    }

    func testAnEndlessStreamIsStoppedAsSoonAsTheDeclaredSizeIsPassed() async throws {
        let stub = FetchStubTransport(bytes: Data(repeating: 0x41, count: 4096), endless: true)
        let (b, root) = try backend(stub)
        let t0 = Date()
        do {
            _ = try await b.download(try item("a", size: 10, data: Data("x".utf8)))
            XCTFail("expected a rejection")
        } catch {
            XCTAssertTrue("\(error)".contains("по-голям от обявения"), "\(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5, "the transfer was not cut")
        XCTAssertTrue(stub.cancelled)
        XCTAssertEqual(files(in: root), [])
    }

    func testFewerBytesThanDeclaredAreRejectedBeforeTheChecksum() async throws {
        let sent = Data("abc".utf8)
        // the sha256 in the item is the sha of what is sent, so only the size check can reject
        let (b, root) = try backend(FetchStubTransport(bytes: sent))
        do {
            _ = try await b.download(try item("a", size: 10, data: sent))
            XCTFail("expected a rejection")
        } catch {
            XCTAssertTrue("\(error)".contains("размерът не съвпада"), "\(error)")
        }
        XCTAssertEqual(files(in: root), [])
    }

    func testAutoDownloadNeverTakesMoreThanTheCap() async throws {
        // the receiver of the auto path has a cap: an item that declares more is refused without a fetch
        let data = Data(repeating: 1, count: 500)
        let stub = FetchStubTransport(bytes: data)
        let root = try tempDir("cap")
        let r = Receiver(root: root, helper: HelperClient(transport: stub), ledger: nil, sizeCap: 100)
        do {
            _ = try await r.handle(try item("a", size: 500, data: data), machine: "devbox")
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue("\(error)".contains("по-голям от позволеното"), "\(error)")
        }
        XCTAssertEqual(stub.fetches, [])
        // an item within the cap that streams more than it declared is cut
        do {
            _ = try await r.handle(try item("b", size: 50, data: data), machine: "devbox")
            XCTFail("expected a rejection")
        } catch {
            XCTAssertTrue("\(error)".contains("по-голям от обявения") || "\(error)".contains("размерът не съвпада"), "\(error)")
        }
    }
}

final class GateTests: SessionDropTestCase {
    func testPayloadMachineIsOverwritten() async throws {
        let line = #"{"v":1,"type":"outbox","items":[{"id":"x","session":"s","sessionName":"n","machine":"buildmac","name":"a","size":5,"sha256":"00","createdAt":"t","acked":false}],"time":"t"}"#
        let base = ScriptedTransport(handler: { _, _, _ in ProcessResult(status: 0) },
                                     streamer: { _ in scriptedStream([line]) })
        let gate = GatedTransport(base: base, limit: 100, machine: "devbox", registry: ItemRegistry(), onLarge: { _ in })
        var out: [Event] = []
        for try await l in try gate.stream("sessiondrop watch").lines {
            out.append(try JSONDecoder().decode(Event.self, from: Data(l.utf8)))
        }
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].items.map(\.machine), ["devbox"])
    }

    private func outbox(_ items: String) -> String {
        #"{"v":1,"type":"outbox","items":[\#(items)],"time":"t"}"#
    }

    private func it(_ id: String, _ size: Int, sha: String = "00") -> String {
        #"{"id":"\#(id)","session":"s","sessionName":"n","machine":"devbox","name":"a","size":\#(size),"sha256":"\#(sha)","createdAt":"t","acked":false}"#
    }

    private func pass(_ lines: [String]) async throws -> [Event] {
        let base = ScriptedTransport(handler: { _, _, _ in ProcessResult(status: 0) },
                                     streamer: { _ in scriptedStream(lines) })
        let gate = GatedTransport(base: base, limit: 100, machine: "devbox", registry: ItemRegistry(), onLarge: { _ in })
        var out: [Event] = []
        for try await l in try gate.stream("sessiondrop watch").lines {
            out.append(try JSONDecoder().decode(Event.self, from: Data(l.utf8)))
        }
        return out
    }

    func testRedeclaringAnIdWithAnotherSizeIsIgnored() async throws {
        let out = try await pass([outbox(it("x", 5)), outbox(it("x", 5000)), outbox(it("x", 5))])
        // the first declaration and its identical re-announcement pass; the bigger one does not
        XCTAssertEqual(out.map { $0.items.map(\.size) }, [[5], [5]])
    }

    func testRedeclaringAnIdWithAnotherChecksumIsIgnored() async throws {
        let out = try await pass([outbox(it("x", 5, sha: "aa")), outbox(it("x", 5, sha: "bb"))])
        XCTAssertEqual(out.count, 1)
    }

    func testAnEventWithDuplicateIdsIsDropped() async throws {
        let out = try await pass([outbox(it("x", 5) + "," + it("x", 90000)), outbox(it("y", 7))])
        XCTAssertEqual(out.map { $0.items.map(\.id) }, [["y"]])
    }

    func testLargeItemsAreDivertedWithTheConnectionMachine() async throws {
        let line = #"{"v":1,"type":"outbox","items":[{"id":"big","session":"s","sessionName":"n","machine":"buildmac","name":"a","size":500,"sha256":"00","createdAt":"t","acked":false}],"time":"t"}"#
        let base = ScriptedTransport(handler: { _, _, _ in ProcessResult(status: 0) },
                                     streamer: { _ in scriptedStream([line]) })
        let seen = LockedBox<[OutboxItem]>([])
        let gate = GatedTransport(base: base, limit: 100, machine: "devbox", registry: ItemRegistry(),
                                  onLarge: { items in seen.set(seen.get() + items) })
        var lines = 0
        for try await _ in try gate.stream("sessiondrop watch").lines { lines += 1 }
        XCTAssertEqual(lines, 0)
        XCTAssertEqual(seen.get().map(\.machine), ["devbox"])
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    func get() -> T { lock.withLock { v } }
    func set(_ n: T) { lock.withLock { v = n } }
}

@MainActor
final class MachineKeyingTests: SessionDropTestCase {
    private var suite = ""

    override func setUp() async throws { suite = "sessiondrop-keying-\(UUID().uuidString)" }
    override func tearDown() async throws { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

    private func model(_ stubs: [String: FetchStubTransport], root: URL) -> AppModel {
        let settings = SettingsModel(defaults: UserDefaults(suiteName: suite)!)
        for m in stubs.keys.sorted() where !settings.machines.contains(m) { try? settings.addMachine(m) }
        settings.removeMachine("devbox")
        for m in stubs.keys.sorted() where !settings.machines.contains(m) { try? settings.addMachine(m) }
        return AppModel(settings: settings, list: SessionListModel(), received: ReceivedModel(), clipboard: FakeClipboard(),
                        factory: { name, _ in
                            MachineBackend(name: name, transport: stubs[name]!, bundle: nil, receiveRoot: root, ledger: nil)
                        })
    }

    func testTwoMachinesAnnouncingTheSameIdKeepSeparateEntriesAndDownloadFromTheirOwnMachine() async throws {
        let root = try tempDir("keying")
        let dataF = Data("from devbox".utf8), dataJ = Data("from buildmac!".utf8)
        let sf = FetchStubTransport(bytes: dataF), sj = FetchStubTransport(bytes: dataJ)
        let m = model(["devbox": sf, "buildmac": sj], root: root)
        m.start(connect: false)
        let itemF = try item("dup", size: Int64(dataF.count), data: dataF)
        let itemJ = try item("dup", size: Int64(dataJ.count), data: dataJ)
        m.announceLarge([itemF], machine: "devbox")
        m.announceLarge([itemJ], machine: "buildmac")
        XCTAssertEqual(m.received.entries.count, 2)
        XCTAssertEqual(Set(m.received.entries.map(\.id)), ["devbox/dup", "buildmac/dup"])
        await m.download("buildmac/dup")
        XCTAssertEqual(sj.fetches, ["dup"])
        XCTAssertEqual(sf.fetches, [])
        XCTAssertEqual(m.received.entry("buildmac/dup")?.status, .done)
        XCTAssertEqual(m.received.entry("devbox/dup")?.status, .pending)
        await m.download("devbox/dup")
        XCTAssertEqual(sf.fetches, ["dup"])
        let pf = try Data(contentsOf: URL(fileURLWithPath: m.received.entry("devbox/dup")!.localPath!))
        let pj = try Data(contentsOf: URL(fileURLWithPath: m.received.entry("buildmac/dup")!.localPath!))
        XCTAssertEqual(pf, dataF)
        XCTAssertEqual(pj, dataJ)
        XCTAssertTrue(m.received.entry("buildmac/dup")!.localPath!.contains("/buildmac/"))
    }

    func testAnItemClaimingAnotherMachineIsNotRoutedThere() async throws {
        let root = try tempDir("keying2")
        let data = Data("payload".utf8)
        let sf = FetchStubTransport(bytes: data), sj = FetchStubTransport(bytes: data)
        let m = model(["devbox": sf, "buildmac": sj], root: root)
        m.start(connect: false)
        // announced on devbox's connection, but the payload says buildmac
        m.announceLarge([try item("x", size: Int64(data.count), data: data, machine: "buildmac")], machine: "devbox")
        XCTAssertEqual(m.received.entries.map(\.machine), ["devbox"])
        XCTAssertNil(m.received.entry("buildmac/x"))
        await m.download("devbox/x")
        XCTAssertEqual(sf.fetches, ["x"])
        XCTAssertEqual(sj.fetches, [])
        XCTAssertTrue(m.received.entry("devbox/x")!.localPath!.contains("/devbox/"))
        // a download request for a key that was never announced goes nowhere
        await m.download("buildmac/x")
        XCTAssertEqual(sj.fetches, [])
    }
}
