import Foundation

/// Result of a drop, paste or send: the helper's `DeliverResult` plus what the client did.
public struct ActionResult: Codable, Sendable, Equatable {
    public var level: String
    public var held: String?
    public var reason: String?
    public var written: [String]?
    /// Files uploaded with `recv`, in order.
    public var uploaded: [RecvResult]
    /// Text this action put on the clipboard (the remote paths), nil if untouched.
    public var clipboard: String?
    /// Delivery failed after the upload: the files are on the machine, the paths are on the
    /// clipboard, and the result is level C (spec principle 3).
    public var deliverError: String?
    /// Files that could not be uploaded (the others are on the machine and on the clipboard).
    public var failed: [FailedUpload]?

    public init(level: String, held: String? = nil, reason: String? = nil, written: [String]? = nil,
                uploaded: [RecvResult] = [], clipboard: String? = nil, deliverError: String? = nil,
                failed: [FailedUpload]? = nil) {
        self.level = level
        self.held = held
        self.reason = reason
        self.written = written
        self.uploaded = uploaded
        self.clipboard = clipboard
        self.deliverError = deliverError
        self.failed = failed
    }
}

public struct FailedUpload: Codable, Sendable, Equatable {
    public var path: String
    public var error: String
}

/// The three user actions of spec §6 on top of `HelperClient`.
public struct Actions: Sendable {
    /// Text longer than this (in Unicode scalars, as the helper counts runes) goes as a `.md` file.
    public static let longText = 4000

    public let helper: HelperClient
    public let clipboard: any Clipboard
    /// Parent for the private directories that hold files made from clipboard content (images,
    /// long text); may be a shared directory such as /tmp.
    public let scratchDir: URL
    public let now: @Sendable () -> Date
    /// Message template for level S (`sessiondrop deliver --template`); nil = the helper's default message.
    public let template: String?

    public init(helper: HelperClient, clipboard: any Clipboard, scratchDir: URL, template: String? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.helper = helper
        self.clipboard = clipboard
        self.scratchDir = scratchDir
        self.template = template
        self.now = now
    }

    /// Drop of files on a session: upload each (`recv`), put the remote paths on the clipboard,
    /// then deliver. Folders are refused before anything is uploaded.
    public func drop(files: [URL], session: String, action: DeliverAction = .paste,
                     note: String? = nil) async throws -> ActionResult {
        guard !files.isEmpty else { throw SessionDropError.nothingToSend }
        for f in files {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: f.path, isDirectory: &isDir) else {
                throw SessionDropError.fileNotFound(f.path)
            }
            if isDir.boolValue { throw SessionDropError.folderNotSupported(f.path) }
        }
        var uploaded: [RecvResult] = []
        var failed: [FailedUpload] = []
        var firstError: Error?
        for f in files {
            do {
                uploaded.append(try await helper.recv(file: f, session: session))
            } catch {
                firstError = firstError ?? error
                failed.append(FailedUpload(path: f.path, error: "\(error)"))
            }
        }
        if uploaded.isEmpty, let firstError {
            throw firstError
        }
        let paths = uploaded.map(\.path)
        let clip = paths.joined(separator: " ")
        try clipboard.writeText(clip)
        if !failed.isEmpty {
            // principle 3: what did reach the machine is on the clipboard; nothing is delivered,
            // so the session never gets half of what the owner dropped
            return ActionResult(level: "C", reason: "upload-failed", uploaded: uploaded, clipboard: clip,
                                deliverError: "not delivered: \(failed.count) of \(files.count) files failed to upload",
                                failed: failed)
        }
        return await deliver(session: session, action: action, paths: paths, text: nil, note: note,
                             uploaded: uploaded, clip: clip)
    }

    /// "Постави" (or "Изпрати" with `action: .send`) of whatever the clipboard holds.
    public func paste(session: String, action: DeliverAction = .paste, note: String? = nil) async throws -> ActionResult {
        switch try clipboard.read() {
        case let .files(urls):
            return try await drop(files: urls, session: session, action: action, note: note)
        case let .image(png):
            let (dir, f) = try writeScratch(png, name: "clipboard-\(stamp()).png")
            defer { try? FileManager.default.removeItem(at: dir) }
            return try await drop(files: [f], session: session, action: action, note: note)
        case let .text(t) where t.unicodeScalars.count > Actions.longText:
            let (dir, f) = try writeScratch(Data(t.utf8), name: "text-\(stamp()).md")
            defer { try? FileManager.default.removeItem(at: dir) }
            return try await drop(files: [f], session: session, action: action, note: note)
        case let .text(t) where !t.isEmpty:
            return await deliver(session: session, action: action, paths: [], text: t, note: note, uploaded: [],
                                 clip: nil)
        default:
            guard let note, !note.isEmpty else { throw SessionDropError.nothingToSend }
            return await deliver(session: session, action: action, paths: [], text: nil, note: note, uploaded: [],
                                 clip: nil)
        }
    }

    /// "Изпрати": the clipboard content as a socket message (level S, else T, else C).
    public func send(session: String, note: String? = nil) async throws -> ActionResult {
        try await paste(session: session, action: .send, note: note)
    }

    private func deliver(session: String, action: DeliverAction, paths: [String], text: String?, note: String?,
                         uploaded: [RecvResult], clip: String?) async -> ActionResult {
        do {
            let d = try await helper.deliver(session: session, action: action, paths: paths, text: text, note: note,
                                           template: template)
            return ActionResult(level: d.level, held: d.held, reason: d.reason, written: d.written, uploaded: uploaded,
                                clipboard: clip)
        } catch let SessionDropError.helper(_, message, _, partial) {
            return ActionResult(level: "C", held: partial?.held, reason: partial?.reason, written: partial?.written,
                                uploaded: uploaded, clipboard: clip, deliverError: message)
        } catch {
            return ActionResult(level: "C", uploaded: uploaded, clipboard: clip, deliverError: "\(error)")
        }
    }

    /// Clipboard content goes into a fresh private directory (mkdtemp, 0700) as a 0600 file
    /// created with O_EXCL; the caller removes the directory when done.
    func writeScratch(_ data: Data, name: String) throws -> (dir: URL, file: URL) {
        let dir = try PrivateTemp.makeDirectory(in: scratchDir, prefix: "sessiondrop-")
        let f = dir.appendingPathComponent(name)
        do {
            try PrivateTemp.write(data, to: f)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        return (dir, f)
    }

    private func stamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: now())
    }
}
