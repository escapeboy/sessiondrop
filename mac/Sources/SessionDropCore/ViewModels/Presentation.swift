import Foundation

// Row presentation (docs/design.md §2, §3): what a session row says, which delivery level the
// owner will get, and what the result of an action looks like. Pure functions; no UI types.

public enum DeliveryLevel: String, Sendable, Equatable {
    case tmux = "T"
    case socket = "S"
    case clipboard = "C"
}

public struct DeliveryPlan: Equatable, Sendable {
    public enum Note: Equatable, Sendable { case none, approvalHeld, approvalMaybe, sessionWaiting }

    public var level: DeliveryLevel
    public var note: Note

    /// "→ в реда за въвеждане" and the like (design §2 table).
    public var text: String {
        var base: String
        switch level {
        case .tmux: base = tr("→ в реда за въвеждане", "→ into the input line")
        case .socket: base = tr("→ като съобщение", "→ as a message")
        case .clipboard: base = tr("→ само clipboard", "→ clipboard only")
        }
        switch note {
        case .none: break
        case .approvalHeld: base += tr(" · чака одобрение", " · waiting for approval")
        case .approvalMaybe: base += tr(" · може да чака одобрение", " · may be waiting for approval")
        case .sessionWaiting: base += tr(" · сесията чака отговор", " · session is waiting for a reply")
        }
        return base
    }

    /// Orange in the UI (the held warnings); never conveyed by colour alone, the words are in `text`.
    public var isWarning: Bool { note == .approvalHeld || note == .approvalMaybe }

    /// VoiceOver wording of the level.
    public var spokenText: String {
        var s: String
        switch level {
        case .tmux: s = tr("ще се постави в реда за въвеждане", "will be pasted into the input line")
        case .socket: s = tr("ще се изпрати като съобщение", "will be sent as a message")
        case .clipboard: s = tr("ще остане само в clipboard-а", "will stay on the clipboard only")
        }
        switch note {
        case .none: break
        case .approvalHeld: s += tr(", чака одобрение", ", waiting for approval")
        case .approvalMaybe: s += tr(", може да чака одобрение", ", may be waiting for approval")
        case .sessionWaiting: s += tr(", сесията чака отговор", ", session is waiting for a reply")
        }
        return s
    }
}

/// Level choice of ADR-0001, computed in the client from `Session.deliver` and `Session.state`.
public enum DeliveryPlanner {
    public static func plan(for s: Session, action: DeliverAction) -> DeliveryPlan {
        let waiting = s.state == "waiting"
        let hasS = s.deliver.contains("socket")
        let tOK = s.deliver.contains("tmux") && !waiting
        let level: DeliveryLevel
        switch action {
        case .paste: level = tOK ? .tmux : (hasS ? .socket : .clipboard)
        case .send: level = hasS ? .socket : (tOK ? .tmux : .clipboard)
        }
        guard level == .socket else { return DeliveryPlan(level: level, note: .none) }
        if waiting { return DeliveryPlan(level: level, note: .sessionWaiting) }
        switch s.inbound {
        case "bypass-held": return DeliveryPlan(level: level, note: .approvalHeld)
        case "unknown": return DeliveryPlan(level: level, note: .approvalMaybe)
        default: return DeliveryPlan(level: level, note: .none)
        }
    }

    public static func other(_ a: DeliverAction) -> DeliverAction { a == .paste ? .send : .paste }
}

/// One visible row of the session list.
public struct SessionRow: Identifiable, Equatable, Sendable {
    public var machine: String
    public var session: Session
    /// 1...9 for the first nine visible rows (⌘N), else nil.
    public var shortcut: Int?

    public init(machine: String, session: Session, shortcut: Int? = nil) {
        self.machine = machine
        self.session = session
        self.shortcut = shortcut
    }

    public var id: String { "\(machine)/\(session.key)" }

    public var title: String {
        if !session.name.isEmpty { return session.name }
        if !session.project.isEmpty { return session.project }
        return session.key
    }

    public var isRemote: Bool { session.remote }

    /// `project · cwd` (design §2 row 2); the cwd is shortened, the full path is `fullPath`.
    public var subtitle: String {
        let cwd = SessionRow.shorten(session.cwd)
        if session.project.isEmpty { return cwd }
        if cwd.isEmpty { return session.project }
        return "\(session.project) · \(cwd)"
    }

    public var fullPath: String { session.cwd }

    public var stateText: String {
        switch session.state {
        case "idle": return tr("В покой", "Idle")
        case "busy": return tr("Заета", "Busy")
        case "waiting":
            if let w = session.waitingFor, !w.isEmpty { return tr("Чака: \(w)", "Waiting: \(w)") }
            return tr("Чака", "Waiting")
        default: return tr("Състоянието е неизвестно", "State unknown")
        }
    }

    /// SF Symbol names: the state is never colour only.
    public var stateSymbol: String {
        switch session.state {
        case "idle": return "circle.fill"
        case "busy": return "arrow.triangle.2.circlepath"
        case "waiting": return "exclamationmark.bubble"
        default: return "questionmark.circle"
        }
    }

    public func plan(_ action: DeliverAction) -> DeliveryPlan {
        DeliveryPlanner.plan(for: session, action: action)
    }

    /// "<име>, проект <проект>, <състояние>, <ниво>" (design §9).
    public func accessibilityLabel(action: DeliverAction) -> String {
        var state = stateText
        state = state.prefix(1).lowercased() + state.dropFirst()
        if session.state == "idle" { state = tr("в покой", "idle") }
        let project = session.project.isEmpty ? tr("няма", "none") : session.project
        return tr("\(title), проект \(project), \(state), \(plan(action).spokenText)",
                  "\(title), project \(project), \(state), \(plan(action).spokenText)")
    }

    /// `/home/<user>` and `/Users/<user>` become `~`; a path that does not fit in `maxLength`
    /// keeps its first two and its last component (`~/code/…/webshop`).
    public static func shorten(_ path: String, maxLength: Int = 34) -> String {
        var p = path
        for prefix in ["/home/", "/Users/"] where p.hasPrefix(prefix) {
            let rest = p.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") {
                p = "~" + rest[slash...]
            } else {
                p = "~"
            }
            break
        }
        if p.count <= maxLength { return p }
        let parts = p.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count > 3 else { return p }
        let head = (p.hasPrefix("/") ? "/" : "") + parts[0] + "/" + parts[1]
        return head + "/…/" + parts[parts.count - 1]
    }
}

// MARK: - results in the row

public struct RowFeedback: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case primary, secondary, orange, red }

    public var text: String
    /// Second line (the helper's `reason`), secondary colour.
    public var detail: String?
    public var symbol: String?
    public var tone: Tone
    /// 0...1 for a determinate bar; nil with `busy` for an indeterminate one.
    public var progress: Double?
    public var busy: Bool
    public var canRetry: Bool
    /// Seconds until the row returns to normal; nil = stays until the next action (design §3).
    public var lifetime: Double?
    /// Successful results are cleared when the popover closes; errors are kept.
    public var clearsOnClose: Bool
    /// The content reached the session (pasted, or sent and not held): a popover opened by the drag
    /// may close by itself (design §6). Not for "only the clipboard", held messages or errors.
    public var delivered: Bool

    public init(text: String, detail: String? = nil, symbol: String? = nil, tone: Tone = .primary,
                progress: Double? = nil, busy: Bool = false, canRetry: Bool = false, lifetime: Double? = nil,
                clearsOnClose: Bool = false, delivered: Bool = false) {
        self.text = text
        self.detail = detail
        self.symbol = symbol
        self.tone = tone
        self.progress = progress
        self.busy = busy
        self.canRetry = canRetry
        self.lifetime = lifetime
        self.clearsOnClose = clearsOnClose
        self.delivered = delivered
    }

    public static let successLifetime = 4.0
    public static let warningLifetime = 10.0

    // progress

    public static func uploading(name: String, index: Int, total: Int, fraction: Double?) -> RowFeedback {
        let prefix = total > 1 ? tr("Качване \(index) от \(total): ", "Uploading \(index) of \(total): ") : tr("Качване: ", "Uploading: ")
        guard let fraction else {
            return RowFeedback(text: tr("Качване…", "Uploading…"), tone: .secondary, busy: true)
        }
        let pct = Int((min(max(fraction, 0), 1) * 100).rounded())
        return RowFeedback(text: "\(prefix)\(name), \(pct) %", tone: .secondary, progress: fraction)
    }

    public static var uploadingSmall: RowFeedback { RowFeedback(text: tr("Качване…", "Uploading…"), tone: .secondary, busy: true) }
    public static var delivering: RowFeedback { RowFeedback(text: tr("Доставка…", "Delivering…"), tone: .secondary, busy: true) }

    // fixed errors

    public static var folder: RowFeedback { RowFeedback(text: tr("Папки не се поддържат", "Folders are not supported"), symbol: "xmark.octagon", tone: .red) }
    public static var clipboardEmpty: RowFeedback { RowFeedback(text: tr("Clipboard-ът е празен", "The clipboard is empty"), symbol: "doc.on.clipboard", tone: .red) }
    public static var mixed: RowFeedback { RowFeedback(text: tr("Грешка: смесено съдържание", "Error: mixed content"), symbol: "xmark.octagon", tone: .red) }

    public static func error(_ reason: String) -> RowFeedback {
        RowFeedback(text: errorText(reason), symbol: "xmark.octagon", tone: .red, canRetry: true)
    }

    /// The feedback for an error thrown by an action.
    public static func from(error: Error) -> RowFeedback {
        if let e = error as? SessionDropError {
            switch e {
            case .folderNotSupported: return .folder
            case .nothingToSend: return .clipboardEmpty
            default: break
            }
        }
        return .error(ErrorReason.describe(error))
    }

    /// The feedback for a finished action (design §3 table).
    public static func from(result r: ActionResult) -> RowFeedback {
        let detail = Self.detail(for: r)
        if let failed = r.failed, !failed.isEmpty {
            let total = r.uploaded.count + failed.count
            let why = ErrorReason.translate(failed[0].error)
            return RowFeedback(text: tr("Качени \(r.uploaded.count) от \(total). \(errorText(why))",
                                       "Uploaded \(r.uploaded.count) of \(total). \(errorText(why))"), symbol: "xmark.octagon",
                               tone: .red, canRetry: true)
        }
        // nothing reached the machine and the delivery failed: an error, not a lower level
        if let e = r.deliverError, !e.isEmpty, r.uploaded.isEmpty { return .error(ErrorReason.translate(e)) }
        switch r.level {
        case "T":
            return RowFeedback(text: tr("Поставено в реда за въвеждане", "Pasted into the input line"), detail: detail, symbol: "checkmark",
                               lifetime: successLifetime, clearsOnClose: true, delivered: true)
        case "S":
            switch r.held ?? "no" {
            case "yes", "expected":
                return RowFeedback(text: tr("Изпратено, чака одобрение в терминала", "Sent, waiting for approval in the terminal"), detail: detail,
                                   symbol: "exclamationmark.triangle", tone: .orange, lifetime: warningLifetime,
                                   clearsOnClose: true)
            case "unknown":
                return RowFeedback(text: tr("Изпратено; може да чака одобрение", "Sent; may be waiting for approval"), detail: detail,
                                   symbol: "exclamationmark.triangle", tone: .orange, lifetime: warningLifetime,
                                   clearsOnClose: true)
            default:
                return RowFeedback(text: tr("Изпратено като съобщение", "Sent as a message"), detail: detail, symbol: "checkmark",
                                   lifetime: successLifetime, clearsOnClose: true, delivered: true)
            }
        default:
            return RowFeedback(text: tr("Качено, пътят е в clipboard-а", "Uploaded, path is on the clipboard"), detail: detail, symbol: "doc.on.clipboard",
                               lifetime: successLifetime, clearsOnClose: true)
        }
    }

    private static func detail(for r: ActionResult) -> String? {
        if let reason = r.reason, !reason.isEmpty {
            return reason == "session-waiting" ? tr("Сесията чака отговор в терминала", "The session is waiting for a reply in the terminal") : reason
        }
        if let e = r.deliverError, !e.isEmpty { return ErrorReason.translate(e) }
        return nil
    }
}

/// Short, owner-readable reasons (design §3 "Причина на грешка").
public enum ErrorReason {
    public static let maxLength = 120

    public static func describe(_ error: Error) -> String {
        if let e = error as? SessionDropError {
            switch e {
            case let .helper(code, message, status, _):
                switch status != 0 ? status : Int32(code) {
                case ExitCode.noSession: return tr("Сесията вече я няма", "The session is gone")
                case ExitCode.undeliverable: return tr("Доставката е недостъпна", "Delivery is unavailable")
                case ExitCode.io: return tr("Грешка при запис на машината", "Write error on the machine")
                default: return translate(message)
                }
            case let .connection(m): return translate(m)
            case let .remoteFailure(m): return translate(m)
            case .helperMissing: return tr("На машината няма sessiondrop", "sessiondrop is not installed on the machine")
            case let .bootstrap(m), let .protocolViolation(m), let .usage(m), let .local(m): return translate(m)
            case .folderNotSupported: return tr("Папки не се поддържат", "Folders are not supported")
            case let .fileNotFound(p): return tr("Файлът не съществува: \(p)", "File not found: \(p)")
            case .nothingToSend: return tr("Clipboard-ът е празен", "The clipboard is empty")
            case .checksumMismatch: return tr("Контролната сума не съвпада", "Checksum mismatch")
            }
        }
        return translate("\(error)")
    }

    /// First line, known ssh cases translated, cut to `maxLength`.
    public static func translate(_ raw: String) -> String {
        // a SessionDropError.helper that was turned into text: "helper error 5 (exit 5): message"
        if raw.hasPrefix("helper error "), let r = raw.range(of: "(exit "),
           let code = Int32(raw[r.upperBound...].prefix(while: \.isNumber)) {
            switch code {
            case ExitCode.noSession: return tr("Сесията вече я няма", "The session is gone")
            case ExitCode.undeliverable: return tr("Доставката е недостъпна", "Delivery is unavailable")
            case ExitCode.io: return tr("Грешка при запис на машината", "Write error on the machine")
            default: break
            }
        }
        let lower = raw.lowercased()
        if lower.contains("timed out") || lower.contains("timeout") { return tr("Връзката изтече", "Connection timed out") }
        if lower.contains("permission denied") { return tr("Отказан достъп (ключ)", "Permission denied (key)") }
        if lower.contains("could not resolve hostname") || lower.contains("name or service not known")
            || lower.contains("nodename nor servname") { return tr("Хостът не е намерен", "Host not found") }
        if lower.contains("no such session") || lower.contains("no session ") { return tr("Сесията вече я няма", "The session is gone") }
        let first = raw.split(whereSeparator: \.isNewline).first.map(String.init) ?? raw
        let t = first.trimmingCharacters(in: .whitespaces)
        if t.count <= maxLength { return t.isEmpty ? tr("неизвестна грешка", "unknown error") : t }
        return String(t.prefix(maxLength - 1)) + "…"
    }
}

// MARK: - age text

public enum AgeText {
    /// "последно обновено преди …" (design §4).
    public static func lastUpdated(_ updated: Date, now: Date) -> String {
        let s = max(0, now.timeIntervalSince(updated))
        let minutes = Int(s / 60)
        if minutes < 1 { return tr("последно обновено преди по-малко от минута", "last updated less than a minute ago") }
        if minutes < 60 { return tr("последно обновено преди \(minutes) мин", "last updated \(minutes) min ago") }
        let hours = minutes / 60
        if hours <= 24 { return tr("последно обновено преди \(hours) ч", "last updated \(hours) h ago") }
        return tr("последно обновено преди \(hours / 24) дни", "last updated \(hours / 24) d ago")
    }

    /// "преди N мин" for received items.
    public static func ago(_ date: Date, now: Date) -> String {
        let s = max(0, now.timeIntervalSince(date))
        let minutes = Int(s / 60)
        if minutes < 1 { return tr("току-що", "just now") }
        if minutes < 60 { return tr("преди \(minutes) мин", "\(minutes) min ago") }
        let hours = minutes / 60
        if hours < 24 { return tr("преди \(hours) ч", "\(hours) h ago") }
        return tr("преди \(hours / 24) дни", "\(hours / 24) d ago")
    }
}

public enum SizeText {
    /// "412 KB", "240 MB" (decimal units as Finder shows them).
    public static func format(_ bytes: Int64) -> String {
        let b = Double(bytes)
        if b < 1000 { return "\(bytes) B" }
        if b < 1_000_000 { return "\(Int((b / 1000).rounded())) KB" }
        if b < 1_000_000_000 { return "\(Int((b / 1_000_000).rounded())) MB" }
        let gb = String(format: "%.1f GB", b / 1_000_000_000)
        return UILanguage.current == .bg ? gb.replacingOccurrences(of: ".", with: ",") : gb
    }
}

/// "Грешка: <reason>", without doubling the word when the reason already starts with it.
public func errorText(_ reason: String) -> String {
    let l = reason.lowercased()
    return l.hasPrefix("грешка") || l.hasPrefix("error") ? reason : tr("Грешка: \(reason)", "Error: \(reason)")
}
