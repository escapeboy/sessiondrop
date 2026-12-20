import Foundation

/// Reconnect delays: 1, 2, 4, 8, 16, 30, 30… s, each with up to `jitter` (fraction) added.
public struct Backoff: Sendable {
    public var steps: [Double]
    public var jitter: Double

    public init(steps: [Double] = [1, 2, 4, 8, 16, 30], jitter: Double = 0.1) {
        self.steps = steps
        self.jitter = jitter
    }

    /// Delay before attempt `n` (1-based). `random` is in 0..<1.
    public func delay(attempt n: Int, random: Double = Double.random(in: 0..<1)) -> Double {
        let base = steps[min(max(n, 1), steps.count) - 1]
        return base + base * jitter * random
    }
}

public enum ConnectionState: Sendable, Equatable, CustomStringConvertible {
    case idle
    case connecting
    case connected
    case backoff(attempt: Int, delay: Double)
    case stopped

    public var description: String {
        switch self {
        case .idle: return "idle"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case let .backoff(a, d): return "backoff(\(a), \(String(format: "%.2f", d))s)"
        case .stopped: return "stopped"
        }
    }
}

public enum MachineEvent: Sendable {
    case state(ConnectionState)
    case hello(helper: String, machine: String)
    case sessions([Session], at: Date)
    case received(ReceivedFile)
    case receiveFailed(id: String, error: String)
    /// Why a connection attempt or a live watch ended.
    case disconnected(String)
}

/// One machine: keeps `sessiondrop watch` running, reconnects with backoff, caches the session list
/// and hands outbox items to a `Receiver` (plan "Machine", criterion 2.4).
///
/// idle → connecting → connected(watch) → backoff(n) → connecting …
/// Items not acked before a disconnect are sent again by the next `watch` (the helper lists every
/// unacked item at start), and the receiver drops repeats, so nothing is lost or written twice.
public actor MachineConnection {
    public typealias Sleeper = @Sendable (Double) async throws -> Void

    public let name: String
    public nonisolated let events: AsyncStream<MachineEvent>
    public private(set) var state: ConnectionState = .idle
    /// Last known session list and when it arrived (the app shows its age when disconnected).
    public private(set) var lastSessions: (sessions: [Session], at: Date)?

    private let helper: HelperClient
    private let receiver: Receiver?
    private let backoff: Backoff
    private let sleeper: Sleeper
    private let prepare: (@Sendable () async throws -> Void)?
    private let idleTimeout: Double
    private let continuation: AsyncStream<MachineEvent>.Continuation
    private var loop: Task<Void, Never>?
    private var cancelWatch: (@Sendable () -> Void)?
    private var lastLine = Date()

    /// - Parameters:
    ///   - prepare: runs before every connection attempt (bootstrap).
    ///   - idleTimeout: no line (the helper pings every 15 s) for this long ends the watch.
    public init(name: String, helper: HelperClient, receiver: Receiver?, backoff: Backoff = Backoff(),
                idleTimeout: Double = 45, prepare: (@Sendable () async throws -> Void)? = nil,
                sleeper: @escaping Sleeper = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.name = name
        self.helper = helper
        self.receiver = receiver
        self.backoff = backoff
        self.idleTimeout = idleTimeout
        self.prepare = prepare
        self.sleeper = sleeper
        (events, continuation) = AsyncStream<MachineEvent>.makeStream(bufferingPolicy: .unbounded)
    }

    public func start() {
        guard loop == nil else { return }
        loop = Task { await self.run() }
    }

    public func stop() async {
        let l = loop
        loop = nil
        cancelWatch?()
        l?.cancel()
        await l?.value
        set(.stopped)
        continuation.finish()
    }

    private func set(_ s: ConnectionState) {
        guard s != state else { return }
        state = s
        continuation.yield(.state(s))
    }

    private func run() async {
        var attempt = 0
        while !Task.isCancelled {
            set(.connecting)
            let why = await connectOnce { attempt = 0 }
            continuation.yield(.disconnected(why))
            if Task.isCancelled { break }
            attempt += 1
            let d = backoff.delay(attempt: attempt)
            set(.backoff(attempt: attempt, delay: d))
            do { try await sleeper(d) } catch { break }
        }
    }

    /// One `watch` session; returns why it ended. `onHello` runs when the helper answers.
    private func connectOnce(onHello: () -> Void) async -> String {
        do {
            try await prepare?()
            let (events, cancel) = try helper.watch()
            cancelWatch = cancel
            defer { cancel(); cancelWatch = nil }
            lastLine = Date()
            let watchdog = Task { [idleTimeout] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(idleTimeout / 3 * 1_000_000_000))
                    if self.idleFor() > idleTimeout { cancel(); return }
                }
            }
            defer { watchdog.cancel() }
            for try await e in events {
                lastLine = Date()
                switch e.type {
                case "hello":
                    onHello()
                    set(.connected)
                    continuation.yield(.hello(helper: e.helper ?? "", machine: e.machine ?? ""))
                case "sessions":
                    let now = Date()
                    lastSessions = (e.sessions, now)
                    continuation.yield(.sessions(e.sessions, at: now))
                case "outbox":
                    await receive(e.items)
                default:
                    break
                }
            }
            return Task.isCancelled ? "stopped" : "watch ended"
        } catch {
            return "\(error)"
        }
    }

    private func idleFor() -> Double { Date().timeIntervalSince(lastLine) }

    private func receive(_ items: [OutboxItem]) async {
        guard let receiver else { return }
        for it in items {
            do {
                let r = try await receiver.handle(it, machine: name)
                continuation.yield(.received(r))
            } catch {
                // not acked: the next watch announces it again
                continuation.yield(.receiveFailed(id: it.id, error: "\(error)"))
            }
        }
    }
}
