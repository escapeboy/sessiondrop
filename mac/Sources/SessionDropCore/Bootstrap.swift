import Foundation

/// The helper binaries shipped with the client: `sessiondrop-<os>-<arch>` in one directory
/// (the layout `scripts/build-helper.sh` writes to `dist/`), all of `version`.
public struct HelperBundle: Sendable, Equatable {
    public var directory: URL
    public var version: String

    public init(directory: URL, version: String) {
        self.directory = directory
        self.version = version
    }

    public func binary(for platform: String) -> URL {
        directory.appendingPathComponent("sessiondrop-\(platform)")
    }
}

public struct BootstrapResult: Codable, Sendable, Equatable {
    /// "current" (nothing to do), "installed" (was missing) or "replaced" (was older or broken).
    public var action: String
    public var previous: String?
    public var version: String
    public var platform: String?
    public var path: String
}

/// First connection (spec §8, plan "Bootstrap"): make sure the machine runs a helper at least as
/// new as the bundled one. Asking about `sessiondrop setup` is the app's job, not this one.
public struct Bootstrapper: Sendable {
    public let transport: any Transport
    public let location: HelperLocation
    public let bundle: HelperBundle

    public init(transport: any Transport, location: HelperLocation, bundle: HelperBundle) {
        self.transport = transport
        self.location = location
        self.bundle = bundle
    }

    public func ensure() async throws -> BootstrapResult {
        let previous: String?
        let action: String
        switch try await probe(ShellQuote.path(location.path)) {
        case let .ok(v):
            if v.protocol == sessiondropProtocolVersion && !HelperVersionOrder.needsUpdate(remote: v.helper, bundled: bundle.version) {
                return BootstrapResult(action: "current", previous: v.helper, version: v.helper, platform: nil,
                                       path: location.path)
            }
            previous = v.helper
            action = "replaced"
        case .missing:
            previous = nil
            action = "installed"
        case let .broken(why):
            // crashes, exits non-zero or prints no version object: replace it
            previous = "broken: \(why)"
            action = "replaced"
        }

        let platform = try await remotePlatform()
        let binary = bundle.binary(for: platform)
        guard FileManager.default.isReadableFile(atPath: binary.path) else {
            throw SessionDropError.bootstrap("no bundled helper for \(platform) at \(binary.path)")
        }
        try await install(binary)
        guard case let .ok(v) = try await probe(ShellQuote.path(location.path)), v.helper == bundle.version else {
            throw SessionDropError.bootstrap("installed helper does not report \(bundle.version)")
        }
        return BootstrapResult(action: action, previous: previous, version: v.helper, platform: platform,
                               path: location.path)
    }

    enum Probe: Equatable {
        case ok(HelperVersion)
        case missing
        case broken(String)
    }

    static let rcMarker = "__sessiondrop_rc="

    /// Runs `<path> version` inside the remote shell and has the shell report the exit status on
    /// stderr, so a helper killed by a signal shows up as rc >= 128 instead of an ssh exit 255
    /// (which would look like a lost connection). `expr` is the helper's path as a shell word,
    /// evaluated after `prelude`.
    func probe(_ expr: String, prelude: String = "") async throws -> Probe {
        var env = ""
        if !location.environment.isEmpty {
            env = "env " + location.environment.map(ShellQuote.quote).joined(separator: " ") + " "
        }
        let line = "\(prelude)\(env)\(expr) version; echo \"\(Bootstrapper.rcMarker)$?\" >&2"
        let r = try await transport.run(line)
        guard let range = r.stderr.range(of: Bootstrapper.rcMarker, options: .backwards),
              let rc = Int(r.stderr[range.upperBound...].prefix(while: { $0.isNumber })) else {
            throw SessionDropError.connection("no status from the remote shell (exit \(r.status)): \(r.stderr)")
        }
        // shown in errors: a binary for another platform makes the shell print its bytes
        let err = String(String(r.stderr[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars.map { $0.properties.isAlphabetic || $0.isASCII && $0.value >= 0x20 && $0.value < 0x7f ? Character($0) : "?" }
            .prefix(200))
        switch rc {
        case 0:
            let line = r.stdout.split(separator: 0x0a).first.map { Data($0) } ?? Data()
            guard let v = try? JSONDecoder().decode(HelperVersion.self, from: line) else {
                return .broken("version printed no version object")
            }
            return .ok(v)
        case 127:
            return .missing
        case 126:
            return .broken("not executable: \(err)")
        case 128...:
            return .broken("killed by signal \(rc - 128)")
        default:
            return .broken("version exited \(rc): \(err)")
        }
    }

    /// `uname -sm` → `linux-amd64`, `linux-arm64` or `darwin-arm64`.
    public func remotePlatform() async throws -> String {
        let r = try await transport.run("uname -sm")
        guard r.status == 0 else { throw SessionDropError.bootstrap("uname failed: \(r.stderr)") }
        let out = String(decoding: r.stdout, as: UTF8.self)
        guard let p = Bootstrapper.platform(uname: out) else {
            throw SessionDropError.bootstrap("unsupported platform \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return p
    }

    public static func platform(uname: String) -> String? {
        let parts = uname.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard parts.count >= 2 else { return nil }
        let os: String
        switch parts[0] {
        case "linux": os = "linux"
        case "darwin": os = "darwin"
        default: return nil
        }
        let arch: String
        switch parts[1] {
        case "x86_64", "amd64": arch = "amd64"
        case "aarch64", "arm64": arch = "arm64"
        default: return nil
        }
        let p = "\(os)-\(arch)"
        return ["linux-amd64", "linux-arm64", "darwin-arm64"].contains(p) ? p : nil
    }

    /// Installs `binary` without touching the working helper until the new one is proven:
    /// stream it to `<path>.new.<random>` in the same directory, check its size and sha256 on the
    /// machine, run its `version`, and only then rename it over `<path>` (atomic, same directory).
    /// On any failure the staged file is removed and the old helper stays as it was.
    func install(_ binary: URL) async throws {
        let (sha, size) = try SHA256.hex(fileAt: binary)
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        let p = ShellQuote.path(location.path)
        let t = "\"$p.new.\(suffix)\""
        let head = "p=\(p); t=\(t); "
        func remove() async { _ = try? await transport.run(head + "rm -f \"$t\"") }

        let up = try await transport.run(head + "mkdir -p \"${p%/*}\" && (umask 077; cat > \"$t\") && chmod 755 \"$t\"",
                                         input: .file(binary), output: .capture)
        guard up.status == 0 else {
            await remove()
            throw SessionDropError.bootstrap("upload failed (exit \(up.status)): \(up.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let sum = try await transport.run(head + "n=$(wc -c < \"$t\") && case $(uname -s) in Darwin) h=$(shasum -a 256 \"$t\");; *) h=$(sha256sum \"$t\");; esac && echo $n ${h%% *}")
        let got = String(decoding: sum.stdout, as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
        guard sum.status == 0, got.count == 2 else {
            await remove()
            throw SessionDropError.bootstrap("cannot check the uploaded file: \(sum.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        guard got[0] == String(size), got[1] == sha else {
            await remove()
            throw SessionDropError.bootstrap("upload corrupted: machine has \(got[0]) bytes sha256 \(got[1]), sent \(size) bytes sha256 \(sha)")
        }
        let staged = try await probe("\"$t\"", prelude: head)
        guard case let .ok(v) = staged, v.helper == bundle.version, v.protocol == sessiondropProtocolVersion else {
            await remove()
            let why: String
            switch staged {
            case let .ok(v): why = "reports \(v.helper) (protocol \(v.protocol)), expected \(bundle.version)"
            case .missing: why = "cannot be started"
            case let .broken(b): why = b
            }
            throw SessionDropError.bootstrap("uploaded helper rejected, old helper kept: \(why)")
        }
        let mv = try await transport.run(head + "mv -f \"$t\" \"$p\"")
        guard mv.status == 0 else {
            await remove()
            throw SessionDropError.bootstrap("rename failed (exit \(mv.status)): \(mv.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
}

/// Version order for helper builds: `v0.2.0`, `0.2.0-rc1`, `dev`.
public enum HelperVersionOrder {
    /// True when the remote helper should be replaced by the bundled one.
    public static func needsUpdate(remote: String, bundled: String) -> Bool {
        if remote == bundled { return false }
        guard let r = parse(remote), let b = parse(bundled) else {
            return true // "dev" or something unparsable on either side: only an exact match is current
        }
        return compare(r, b) < 0
    }

    struct Parsed {
        var numbers: [Int]
        var pre: String?
    }

    static func parse(_ s: String) -> Parsed? {
        var t = Substring(s)
        if t.hasPrefix("v") { t = t.dropFirst() }
        let main: Substring
        var pre: String?
        if let dash = t.firstIndex(of: "-") {
            main = t[..<dash]
            pre = String(t[t.index(after: dash)...])
        } else {
            main = t
        }
        let nums = main.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !nums.isEmpty, nums.allSatisfy({ $0 != nil }) else { return nil }
        return Parsed(numbers: nums.map { $0! }, pre: pre)
    }

    static func compare(_ a: Parsed, _ b: Parsed) -> Int {
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let x = i < a.numbers.count ? a.numbers[i] : 0
            let y = i < b.numbers.count ? b.numbers[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        switch (a.pre, b.pre) {
        case (nil, nil): return 0
        case (nil, _): return 1 // a release is newer than its pre-release
        case (_, nil): return -1
        case let (x?, y?): return comparePre(x, y)
        }
    }

    /// Pre-release labels compare by runs of digits as numbers and the rest as text: `rc2` < `rc10`.
    static func comparePre(_ a: String, _ b: String) -> Int {
        let x = runs(a), y = runs(b)
        for i in 0..<min(x.count, y.count) where x[i] != y[i] {
            if let m = Int(x[i]), let n = Int(y[i]) { return m < n ? -1 : 1 }
            return x[i] < y[i] ? -1 : 1
        }
        return x.count == y.count ? 0 : (x.count < y.count ? -1 : 1)
    }

    static func runs(_ s: String) -> [String] {
        var out: [String] = []
        for c in s {
            if let last = out.last, let l = last.last, l.isNumber == c.isNumber {
                out[out.count - 1].append(c)
            } else {
                out.append(String(c))
            }
        }
        return out
    }
}
