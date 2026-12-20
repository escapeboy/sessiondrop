import Foundation
import SessionDropCore

let usage = """
usage: sessiondropctl [global options] <command> [args]

global options:
  --host <alias>          ssh host alias from ~/.ssh/config (required)
  --ssh-opt <arg>         extra ssh argument, repeatable (e.g. --ssh-opt -F --ssh-opt <config>)
  --remote-path <path>    helper path on the machine (default: ~/.local/bin/sessiondrop)
  --remote-env K=V        environment for every helper call, repeatable
  --control-dir <dir>     directory for ControlMaster sockets
  --helper-dir <dir>      bundled helpers (sessiondrop-<os>-<arch>); enables bootstrap before the command
  --helper-version <v>    version of the bundled helpers (default: <helper-dir>/VERSION)

commands:
  version                                   remote helper version (no bootstrap)
  bootstrap                                 install or update the helper (needs --helper-dir)
  sessions
  drop <file>… --session <key> [--send] [--note <t>]
  paste --session <key> [--from-file <f>… | --text <t> | --image <png>] [--send] [--note <t>]
  send --session <key> [<file>… | --text <t> | --image <png>] [--note <t>] [--template <t>]   (template: level S only)
  watch [--receive-dir <d>] [--state-dir <d>] [--exit-after <n>] [--max-seconds <s>]
                                            --state-dir keeps received ids (received-<host>.json)
                                            default: \(defaultStateDir())
  fetch <id> --out <file>                   <file> must not exist (created 0600, O_EXCL)
  ack <id>
  master check|exit                         ControlMaster state (pid) / stop it

Output is JSON (one object, or JSON lines for watch). Exit codes: 0 ok, 2 usage, 3 no session,
4 level unavailable, 5 I/O, 6 ssh connection, 7 helper missing or bootstrap failed.
On Linux there is no system clipboard: paste and send take their content from options.
"""

func defaultStateDir() -> String {
    #if os(macOS)
    return NSHomeDirectory() + "/Library/Application Support/SessionDrop"
    #else
    let env = ProcessInfo.processInfo.environment
    return (env["XDG_STATE_HOME"] ?? ((env["HOME"] ?? NSHomeDirectory()) + "/.local/state")) + "/sessiondrop"
    #endif
}

struct Options {
    var host = ""
    var sshOpts: [String] = []
    var remotePath = HelperLocation.defaultPath
    var remoteEnv: [String] = []
    var controlDir: String?
    var helperDir: String?
    var helperVersion: String?
    var command = ""
    var positional: [String] = []
    var flags: [String: [String]] = [:]
    var switches: Set<String> = []

    func value(_ k: String) -> String? { flags[k]?.last }
    func values(_ k: String) -> [String] { flags[k] ?? [] }
}

let valueFlags: Set<String> = ["--session", "--note", "--template", "--from-file", "--text", "--image", "--receive-dir", "--out",
                               "--exit-after", "--max-seconds", "--state-dir"]
let switchFlags: Set<String> = ["--send"]

func parse(_ argv: [String]) throws -> Options {
    var o = Options()
    var i = 0
    func next(_ name: String) throws -> String {
        i += 1
        guard i < argv.count else { throw SessionDropError.usage("\(name) needs a value") }
        return argv[i]
    }
    while i < argv.count {
        var a = argv[i]
        var inline: String?
        if a.hasPrefix("--"), let eq = a.firstIndex(of: "=") {
            inline = String(a[a.index(after: eq)...])
            a = String(a[..<eq])
        }
        let val: () throws -> String = { if let inline { return inline }; return try next(a) }
        switch a {
        case "-h", "--help":
            print(usage)
            exit(0)
        case "--host": o.host = try val()
        case "--ssh-opt": o.sshOpts.append(try val())
        case "--remote-path": o.remotePath = try val()
        case "--remote-env":
            let kv = try val()
            guard kv.contains("=") else { throw SessionDropError.usage("--remote-env wants K=V") }
            o.remoteEnv.append(kv)
        case "--control-dir": o.controlDir = try val()
        case "--helper-dir": o.helperDir = try val()
        case "--helper-version": o.helperVersion = try val()
        default:
            if valueFlags.contains(a) {
                o.flags[a, default: []].append(try val())
            } else if switchFlags.contains(a) {
                o.switches.insert(a)
            } else if a.hasPrefix("--") {
                throw SessionDropError.usage("unknown option \(a)")
            } else if o.command.isEmpty {
                o.command = a
            } else {
                o.positional.append(a)
            }
        }
        i += 1
    }
    guard !o.command.isEmpty else { throw SessionDropError.usage(usage) }
    guard !o.host.isEmpty else { throw SessionDropError.usage("--host <alias> is required") }
    return o
}

// MARK: - output

let encoder: JSONEncoder = {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return e
}()

/// Prints `value` as one JSON object with "v": 1 merged in, like the helper does.
func emit<T: Encodable>(_ value: T) {
    guard let data = try? encoder.encode(value),
          var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
    obj["v"] = 1
    emitObject(obj)
}

func emitObject(_ obj: [String: Any]) {
    guard let out = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
    else { return }
    FileHandle.standardOutput.write(out + Data("\n".utf8))
}

func fail(_ e: Error) -> Never {
    let pe = (e as? SessionDropError) ?? .local("\(e)")
    var obj: [String: Any] = ["v": 1, "error": ["code": Int(pe.exitCode), "message": pe.description]]
    if case let .helper(_, _, _, partial?) = pe, let d = try? encoder.encode(partial),
       let extra = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
        obj.merge(extra) { a, _ in a }
    }
    emitObject(obj)
    exit(pe.exitCode)
}

// MARK: - commands

struct Context {
    let options: Options
    let transport: SSHTransport
    let helper: HelperClient

    init(_ o: Options) {
        options = o
        var cfg = SSHConfig(host: o.host, extraOptions: o.sshOpts)
        if let d = o.controlDir { cfg.controlDir = d }
        transport = SSHTransport(config: cfg)
        helper = HelperClient(transport: transport, location: HelperLocation(path: o.remotePath, environment: o.remoteEnv))
    }

    func bundle() throws -> HelperBundle? {
        guard let dir = options.helperDir else { return nil }
        var version = options.helperVersion
        if version == nil {
            let vf = URL(fileURLWithPath: dir).appendingPathComponent("VERSION")
            version = (try? String(contentsOf: vf, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let version, !version.isEmpty else {
            throw SessionDropError.usage("--helper-dir needs --helper-version or a VERSION file")
        }
        return HelperBundle(directory: URL(fileURLWithPath: dir), version: version)
    }

    func bootstrapper() throws -> Bootstrapper? {
        guard let b = try bundle() else { return nil }
        return Bootstrapper(transport: transport, location: helper.location, bundle: b)
    }

    func session() throws -> String {
        guard let s = options.value("--session"), !s.isEmpty else { throw SessionDropError.usage("--session is required") }
        return s
    }

    func actions(clipboard: FakeClipboard) -> Actions {
        // Actions makes its own mkdtemp directory under this and removes it afterwards
        Actions(helper: helper, clipboard: clipboard, scratchDir: FileManager.default.temporaryDirectory,
                template: options.value("--template"))
    }

    /// Clipboard content from --from-file / --image / --text (the stand-in for NSPasteboard on Linux).
    func clipboardFromOptions(extraFiles: [String] = []) throws -> FakeClipboard {
        let files = options.values("--from-file") + extraFiles
        let sources = [!files.isEmpty, options.value("--image") != nil, options.value("--text") != nil].filter { $0 }
        guard sources.count <= 1 else { throw SessionDropError.usage("give only one of files, --image, --text") }
        if !files.isEmpty { return FakeClipboard(.files(files.map { URL(fileURLWithPath: $0) })) }
        if let img = options.value("--image") {
            guard let d = FileManager.default.contents(atPath: img) else { throw SessionDropError.fileNotFound(img) }
            return FakeClipboard(.image(d))
        }
        if let t = options.value("--text") { return FakeClipboard(.text(t)) }
        return FakeClipboard(.empty)
    }
}

func runCommand(_ o: Options) async throws {
    let ctx = Context(o)
    if o.command != "version" && o.command != "bootstrap" && o.command != "master", let b = try ctx.bootstrapper() {
        _ = try await b.ensure()
    }
    switch o.command {
    case "version":
        emit(try await ctx.helper.version())
    case "bootstrap":
        guard let b = try ctx.bootstrapper() else { throw SessionDropError.usage("bootstrap needs --helper-dir") }
        emit(try await b.ensure())
    case "sessions":
        struct Out: Encodable { var sessions: [Session] }
        emit(Out(sessions: try await ctx.helper.sessions()))
    case "drop":
        guard !o.positional.isEmpty else { throw SessionDropError.usage("drop needs at least one file") }
        let clip = FakeClipboard()
        let r = try await ctx.actions(clipboard: clip).drop(
            files: o.positional.map { URL(fileURLWithPath: $0) }, session: try ctx.session(),
            action: o.switches.contains("--send") ? .send : .paste, note: o.value("--note"))
        emit(r)
    case "paste", "send":
        let clip = try ctx.clipboardFromOptions(extraFiles: o.command == "send" ? o.positional : [])
        if o.command == "paste" && !o.positional.isEmpty { throw SessionDropError.usage("paste takes files with --from-file") }
        let a = ctx.actions(clipboard: clip)
        let r = o.command == "send" || o.switches.contains("--send")
            ? try await a.send(session: try ctx.session(), note: o.value("--note"))
            : try await a.paste(session: try ctx.session(), note: o.value("--note"))
        emit(r)
    case "fetch":
        guard o.positional.count == 1, let out = o.value("--out") else { throw SessionDropError.usage("fetch <id> --out <file>") }
        let url = URL(fileURLWithPath: out)
        try await ctx.helper.fetch(id: o.positional[0], to: url)
        let (sha, size) = try SHA256.hex(fileAt: url)
        emitObject(["v": 1, "id": o.positional[0], "path": url.path, "sha256": sha, "size": size])
    case "ack":
        guard o.positional.count == 1 else { throw SessionDropError.usage("ack <id>") }
        try await ctx.helper.ack(id: o.positional[0])
        emitObject(["v": 1, "id": o.positional[0], "acked": true])
    case "master":
        switch o.positional.first {
        case "check":
            let pid = try await ctx.transport.masterPID()
            emitObject(["v": 1, "master": pid != nil, "pid": pid ?? 0, "controlPath": ctx.transport.config.controlPath])
        case "exit":
            emitObject(["v": 1, "exited": try await ctx.transport.exitMaster()])
        default:
            throw SessionDropError.usage("master check|exit")
        }
    case "watch":
        try await watch(ctx)
    default:
        throw SessionDropError.usage("unknown command \(o.command)\n\(usage)")
    }
}

func watch(_ ctx: Context) async throws {
    let o = ctx.options
    let ledger = URL(fileURLWithPath: o.value("--state-dir") ?? defaultStateDir())
        .appendingPathComponent("received-\(o.host.replacingOccurrences(of: "/", with: "_")).json")
    let receiver = o.value("--receive-dir").map {
        Receiver(root: URL(fileURLWithPath: $0), helper: ctx.helper, ledger: ledger)
    }
    let exitAfter = Int(o.value("--exit-after") ?? "") ?? 0
    var prepare: (@Sendable () async throws -> Void)?
    if let boot = try ctx.bootstrapper() {
        prepare = { _ = try await boot.ensure() }
    }
    let machine = MachineConnection(name: o.host, helper: ctx.helper, receiver: receiver, prepare: prepare)
    if let s = o.value("--max-seconds"), let secs = Double(s) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            await machine.stop()
        }
    }
    await machine.start()
    let stamp = ISO8601DateFormatter()
    var received = 0
    for await ev in machine.events {
        var obj: [String: Any] = ["v": 1, "at": stamp.string(from: Date())]
        switch ev {
        case let .state(s):
            obj["event"] = "state"
            obj["state"] = s.description
        case let .hello(h, m):
            obj["event"] = "hello"
            obj["helper"] = h
            obj["machine"] = m
        case let .sessions(ss, _):
            obj["event"] = "sessions"
            obj["sessions"] = ss.map { ["key": $0.key, "name": $0.name, "state": $0.state] }
        case let .received(r):
            obj["event"] = "received"
            if let d = try? encoder.encode(r), let m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                obj["file"] = m
            }
            if !r.duplicate { received += 1 }
        case let .receiveFailed(id, err):
            obj["event"] = "receive-failed"
            obj["id"] = id
            obj["error"] = err
        case let .disconnected(why):
            obj["event"] = "disconnected"
            obj["reason"] = why
        }
        emitObject(obj)
        if exitAfter > 0 && received >= exitAfter {
            await machine.stop()
        }
    }
}

do {
    let o = try parse(Array(CommandLine.arguments.dropFirst()))
    try await runCommand(o)
} catch {
    fail(error)
}
