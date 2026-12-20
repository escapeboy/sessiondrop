import Foundation

/// Runs shell command lines on one machine. The real one is `SSHTransport`; tests use fakes.
/// `commandLine` is already quoted for the remote shell (see `ShellQuote`).
public protocol Transport: Sendable {
    func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult
    func stream(_ commandLine: String) throws -> LineStream
}

extension Transport {
    public func run(_ commandLine: String) async throws -> ProcessResult {
        try await run(commandLine, input: .none, output: .capture)
    }
}

/// Settings for the system ssh (spec principle 2: `/usr/bin/ssh` and the user's ssh config,
/// no SSH library). `host` is an alias from the ssh config.
public struct SSHConfig: Sendable, Equatable {
    public var host: String
    public var sshPath: String
    /// Extra arguments placed before the host, e.g. ["-F", "/path/config"] for tests.
    public var extraOptions: [String]
    /// Directory for ControlMaster sockets (created 0700). See `controlPath` for the length limit.
    public var controlDir: String
    public var controlPersist: Int
    public var connectTimeout: Int

    public init(host: String, sshPath: String = "/usr/bin/ssh", extraOptions: [String] = [],
                controlDir: String = SSHConfig.defaultControlDir(), controlPersist: Int = 60, connectTimeout: Int = 15) {
        self.host = host
        self.sshPath = sshPath
        self.extraOptions = extraOptions
        self.controlDir = controlDir
        self.controlPersist = controlPersist
        self.connectTimeout = connectTimeout
    }

    public static func defaultControlDir() -> String {
        #if os(macOS)
        return NSHomeDirectory() + "/Library/Caches/SessionDrop/cm"
        #else
        let base = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? (NSHomeDirectory() + "/.cache")
        return base + "/sessiondrop/cm"
        #endif
    }

    /// A Unix socket path holds at most 103 bytes on macOS (104 with the NUL), and while ssh creates
    /// the master it binds `<ControlPath>.<16 random chars>`. `cm-%C` (43 bytes) under
    /// ~/Library/Caches/SessionDrop/cm overflowed that for an 8-letter user name ("unix_listener: path
    /// ... too long"), so the name is a 16-hex hash of the alias and options, and a directory that is
    /// still too long turns multiplexing off instead of breaking every connection.
    static let socketPathMax = 103
    static let sshTempSuffix = 17

    public var controlPath: String {
        let key = ([host] + extraOptions).joined(separator: "\u{0}")
        let p = controlDir + "/" + String(SHA256.hex(Data(key.utf8)).prefix(16))
        return p.utf8.count + SSHConfig.sshTempSuffix <= SSHConfig.socketPathMax ? p : "none"
    }

    /// Options shared by every ssh invocation (plan-phase-2 "Transport").
    public var commonOptions: [String] {
        let cp = controlPath
        let mux = cp == "none" ? ["-o", "ControlMaster=no", "-o", "ControlPath=none"]
            : ["-o", "ControlMaster=auto", "-o", "ControlPath=\(cp)", "-o", "ControlPersist=\(controlPersist)"]
        return mux + ["-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                      "-o", "ConnectTimeout=\(connectTimeout)"] + extraOptions
    }

    /// Full argument list for running `commandLine` on the host.
    public func arguments(for commandLine: String) -> [String] {
        commonOptions + ["-T", "--", host, commandLine]
    }

    /// Arguments for a control command (`check`, `exit`) on the master.
    public func controlArguments(_ op: String) -> [String] {
        commonOptions + ["-O", op, "--", host]
    }
}

public struct SSHTransport: Transport {
    public let config: SSHConfig

    public init(config: SSHConfig) {
        self.config = config
    }

    func prepare() throws {
        try FileManager.default.createDirectory(atPath: config.controlDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    public func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
        try prepare()
        let r = try await ProcessRunner.run(config.sshPath, config.arguments(for: commandLine), input: input,
                                            output: output)
        if r.status == 255 && !r.signaled {
            // OpenSSH also exits 255 (usually with nothing on stderr) when the remote command is
            // killed by a signal, e.g. a crashing helper. If a trivial command gets through, the
            // link is fine and the failure is the command's.
            if let probe = try? await ProcessRunner.run(config.sshPath, config.arguments(for: "true")),
               probe.status == 0 {
                let err = SSHTransport.lastLines(r.stderr)
                throw SessionDropError.remoteFailure("remote command ended without an exit status (killed by a signal?)"
                                               + (err.isEmpty ? "" : ": \(err)"))
            }
            throw SessionDropError.connection(SSHTransport.lastLines(r.stderr))
        }
        return r
    }

    public func stream(_ commandLine: String) throws -> LineStream {
        try prepare()
        return try LineStream.spawn(config.sshPath, config.arguments(for: commandLine)) { status, stderr in
            if status == 255 { return SessionDropError.connection(SSHTransport.lastLines(stderr)) }
            return SessionDropError.protocolViolation("stream exited with \(status): \(SSHTransport.lastLines(stderr))")
        }
    }

    /// State of the ControlMaster for this host: its pid when one is running.
    public func masterPID() async throws -> Int? {
        try prepare()
        let r = try await ProcessRunner.run(config.sshPath, config.controlArguments("check"))
        guard r.status == 0 else { return nil }
        // "Master running (pid=12345)"
        guard let range = r.stderr.range(of: "pid=") else { return nil }
        let digits = r.stderr[range.upperBound...].prefix(while: { $0.isNumber })
        return Int(digits)
    }

    /// Asks the master to exit (`ssh -O exit`). Returns false when no master was running.
    @discardableResult
    public func exitMaster() async throws -> Bool {
        try prepare()
        let r = try await ProcessRunner.run(config.sshPath, config.controlArguments("exit"))
        return r.status == 0
    }

    static func lastLines(_ s: String, max: Int = 3) -> String {
        let lines = s.split(whereSeparator: \.isNewline).map(String.init)
        return lines.suffix(max).joined(separator: " | ")
    }
}
