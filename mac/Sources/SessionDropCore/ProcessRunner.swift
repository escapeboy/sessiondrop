import Foundation
#if canImport(Glibc)
import Glibc
#endif

public enum ProcessInput: Sendable {
    case none
    case file(URL)
    case data(Data)
}

public enum ProcessOutput: Sendable {
    case capture
    /// Stream stdout into this new file (O_EXCL, 0600: fails if the path exists).
    case file(URL)
}

public struct ProcessResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: String
    /// Ended by a signal (status is then the signal number).
    public var signaled: Bool

    public init(status: Int32, stdout: Data = Data(), stderr: String = "", signaled: Bool = false) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.signaled = signaled
    }
}

/// `Process` is not declared Sendable on every platform; it is only touched under these rules:
/// configured before `run()`, then only `terminate()`/`processIdentifier` from other threads.
final class ProcessBox: @unchecked Sendable {
    let process = Process()

    /// Sets the command. On Linux it runs under a small `/bin/sh` parent (see the note below).
    func configure(_ executable: String, _ arguments: [String]) throws {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw SessionDropError.local("cannot run \(executable): not an executable file")
        }
        #if os(Linux)
        // swift-corelibs-foundation notices a child's exit by EOF on a socket the child inherits,
        // then calls a blocking waitpid() on its single process-manager thread. OpenSSH closes all
        // inherited fds at start (closefrom), so a long-running ssh (`sessiondrop watch`) parks that
        // thread in waitpid() for its whole life and no other child's exit is seen until it ends.
        // The sh parent keeps the socket open until the command has exited ("; exit $?" stops sh
        // from exec'ing the command in its place). Darwin's Foundation does not work this way.
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "\"$0\" \"$@\"; exit $?", executable] + arguments
        #else
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        #endif
    }

    /// SIGTERM to the command. On Linux to its process group (Foundation spawns each child as a
    /// group leader), so the sh parent and the command both get it.
    func terminate() {
        guard process.isRunning else { return }
        #if os(Linux)
        kill(-process.processIdentifier, SIGTERM)
        #else
        process.terminate()
        #endif
    }
}

/// Runs a local executable with blocking I/O on background threads (no FileHandle async APIs,
/// which differ between Darwin and swift-corelibs-foundation).
public enum ProcessRunner {
    public static func run(_ executable: String, _ arguments: [String], input: ProcessInput = .none,
                           output: ProcessOutput = .capture) async throws -> ProcessResult {
        let box = ProcessBox()
        let p = box.process
        try box.configure(executable, arguments)

        var inputPipe: Pipe?
        var inFile: FileHandle?
        switch input {
        case .none:
            p.standardInput = FileHandle.nullDevice
        case let .file(url):
            let fh = try FileHandle(forReadingFrom: url)
            inFile = fh
            p.standardInput = fh
        case .data:
            let pipe = Pipe()
            inputPipe = pipe
            p.standardInput = pipe
        }
        let outPipe = Pipe()
        var outFile: FileHandle?
        switch output {
        case .capture:
            p.standardOutput = outPipe
        case let .file(url):
            let fh = try PrivateTemp.createFile(at: url)
            outFile = fh
            p.standardOutput = fh
        }
        let errPipe = Pipe()
        p.standardError = errPipe
        let inHandle = inFile, outHandle = outFile

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ProcessResult, Error>) in
                do {
                    try p.run()
                } catch {
                    try? outHandle?.close()
                    try? inHandle?.close()
                    cont.resume(throwing: SessionDropError.local("cannot run \(executable): \(error)"))
                    return
                }
                if case let .data(d) = input, let pipe = inputPipe {
                    let w = pipe.fileHandleForWriting
                    Thread.detachNewThread {
                        try? w.write(contentsOf: d)
                        try? w.close()
                    }
                }
                let group = DispatchGroup()
                let collected = Collected()
                if case .capture = output {
                    group.enter()
                    let r = outPipe.fileHandleForReading
                    Thread.detachNewThread {
                        collected.setOut(r.readDataToEndOfFile())
                        group.leave()
                    }
                }
                group.enter()
                let er = errPipe.fileHandleForReading
                Thread.detachNewThread {
                    collected.setErr(er.readDataToEndOfFile())
                    group.leave()
                }
                Thread.detachNewThread {
                    box.process.waitUntilExit()
                    group.wait()
                    try? outHandle?.close()
                    try? inHandle?.close()
                    let pr = box.process
                    cont.resume(returning: ProcessResult(
                        status: pr.terminationStatus, stdout: collected.out,
                        stderr: String(decoding: collected.err, as: UTF8.self),
                        signaled: pr.terminationReason == .uncaughtSignal))
                }
            }
        } onCancel: {
            box.terminate()
        }
    }
}

final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var _out = Data()
    private var _err = Data()
    var out: Data { lock.withLock { _out } }
    var err: Data { lock.withLock { _err } }
    func setOut(_ d: Data) { lock.withLock { _out = d } }
    func setErr(_ d: Data) { lock.withLock { _err = d } }
}

/// A long-running remote command whose stdout arrives as lines (used for `sessiondrop watch`).
public struct LineStream: Sendable {
    public let lines: AsyncThrowingStream<String, Error>
    /// Ends the command: closes its stdin (the helper's `watch` stops on EOF) and terminates ssh.
    public let cancel: @Sendable () -> Void

    public init(lines: AsyncThrowingStream<String, Error>, cancel: @escaping @Sendable () -> Void) {
        self.lines = lines
        self.cancel = cancel
    }

    /// Starts `executable` and splits its stdout on "\n". The stream finishes when the process
    /// exits: normally for exit 0, otherwise with `failure(status, stderr)`.
    public static func spawn(_ executable: String, _ arguments: [String],
                             failure: @escaping @Sendable (Int32, String) -> Error) throws -> LineStream {
        let box = ProcessBox()
        let p = box.process
        try box.configure(executable, arguments)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        let (stream, cont) = AsyncThrowingStream<String, Error>.makeStream()
        do {
            try p.run()
        } catch {
            throw SessionDropError.local("cannot run \(executable): \(error)")
        }
        let collected = Collected()
        let errDone = DispatchSemaphore(value: 0)
        let er = errPipe.fileHandleForReading
        Thread.detachNewThread {
            collected.setErr(er.readDataToEndOfFile())
            errDone.signal()
        }
        let r = outPipe.fileHandleForReading
        Thread.detachNewThread {
            var pending = Data()
            while true {
                let chunk = r.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while let nl = pending.firstIndex(of: 0x0a) {
                    let line = pending[pending.startIndex..<nl]
                    pending = Data(pending[pending.index(after: nl)...])
                    cont.yield(String(decoding: line, as: UTF8.self))
                }
            }
            if !pending.isEmpty { cont.yield(String(decoding: pending, as: UTF8.self)) }
            box.process.waitUntilExit()
            errDone.wait()
            let status = box.process.terminationStatus
            if status == 0 && box.process.terminationReason == .exit {
                cont.finish()
            } else {
                cont.finish(throwing: failure(status, String(decoding: collected.err, as: UTF8.self)))
            }
        }
        let w = inPipe.fileHandleForWriting
        let closed = Once()
        let cancel: @Sendable () -> Void = {
            guard closed.first() else { return }
            try? w.close()
            box.terminate()
        }
        cont.onTermination = { _ in cancel() }
        return LineStream(lines: stream, cancel: cancel)
    }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }
}
