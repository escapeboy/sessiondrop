import Foundation

/// Exit codes of the helper (spec §4), plus the client's own.
public enum ExitCode {
    public static let ok: Int32 = 0
    public static let usage: Int32 = 2
    public static let noSession: Int32 = 3
    public static let undeliverable: Int32 = 4
    public static let io: Int32 = 5
    /// Client only: ssh could not reach the machine (ssh exit 255).
    public static let connection: Int32 = 6
    /// Client only: the helper is missing or could not be installed/updated.
    public static let bootstrap: Int32 = 7
}

public enum SessionDropError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The helper answered with `{"error":…}`; `deliver` carries its partial result on exit 4.
    case helper(code: Int, message: String, exitStatus: Int32, deliver: DeliverResult?)
    /// ssh failed (exit 255): no route, auth, host key, ProxyCommand failure.
    case connection(String)
    /// ssh got through but the remote command died without an exit status (killed by a signal).
    case remoteFailure(String)
    /// The helper binary is not on the machine (exit 126/127 from the remote shell).
    case helperMissing(String)
    case bootstrap(String)
    /// The command ran but its output was not what the protocol promises.
    case protocolViolation(String)
    case folderNotSupported(String)
    case fileNotFound(String)
    case nothingToSend
    case checksumMismatch(expected: String, actual: String)
    case usage(String)
    case local(String)

    public var description: String {
        switch self {
        case let .helper(code, message, status, _): return "helper error \(code) (exit \(status)): \(message)"
        case let .connection(m): return "ssh: \(m)"
        case let .remoteFailure(m): return "remote: \(m)"
        case let .helperMissing(m): return "helper missing: \(m)"
        case let .bootstrap(m): return "bootstrap: \(m)"
        case let .protocolViolation(m): return "protocol: \(m)"
        case let .folderNotSupported(p): return tr("Папки не се поддържат: \(p)", "Folders are not supported: \(p)")
        case let .fileNotFound(p): return "no such file: \(p)"
        case .nothingToSend: return "nothing to send"
        case let .checksumMismatch(e, a): return "sha256 mismatch: expected \(e), got \(a)"
        case let .usage(m): return m
        case let .local(m): return m
        }
    }

    /// Exit code sessiondropctl uses for this error.
    public var exitCode: Int32 {
        switch self {
        case let .helper(code, _, status, _): return status != 0 ? status : Int32(code)
        case .connection: return ExitCode.connection
        case .helperMissing, .bootstrap: return ExitCode.bootstrap
        case .usage, .folderNotSupported, .nothingToSend: return ExitCode.usage
        case .remoteFailure, .protocolViolation, .fileNotFound, .checksumMismatch, .local: return ExitCode.io
        }
    }
}
