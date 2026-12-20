import Foundation
import Observation

public enum PopoverTab: String, Sendable, Equatable { case sessions, received }

public enum EscapeOutcome: Equatable, Sendable {
    case closedNoteField
    case clearedSearch
    case cancelledPending
    case closePopover
}

/// What a row action works on: the Mac clipboard, or the content that was dropped on the icon.
public enum ActionSource: Sendable, Equatable {
    case clipboard
    case content(PendingContent)
}

/// The popover's model: machines, list, received files, per-row results and the actions
/// (docs/design.md §1–§7). The AppKit layer only draws it and feeds it drops and keys.
@MainActor
@Observable
public final class AppModel {
    public typealias BackendFactory = @MainActor (_ machine: String, _ settings: SettingsModel) -> MachineBackend

    public let settings: SettingsModel
    public let list: SessionListModel
    public let received: ReceivedModel
    public var tab: PopoverTab = .sessions
    /// Content dropped on the icon, waiting for a session (design §6).
    public private(set) var pending: PendingContent?
    /// Row whose "Изпрати" note field is open.
    public var noteRowID: String?
    public private(set) var feedback: [String: RowFeedback] = [:]
    /// Text for VoiceOver announcements (design §9); the view posts it when it changes.
    public private(set) var announcement: String?
    public private(set) var popoverOpen = false
    /// Set by the app: a file arrived (quarantine, notification).
    @ObservationIgnored public var onReceivedFile: (@MainActor (ReceivedFile) -> Void)?
    /// Set by the app: open settings → machines.
    @ObservationIgnored public var onNeedMachines: (@MainActor () -> Void)?
    /// Set by the status item: a drop on a row has its result (auto-close, design §6).
    @ObservationIgnored public var onDropFinished: (@MainActor (RowFeedback?) -> Void)?

    @ObservationIgnored private let clipboard: any Clipboard
    @ObservationIgnored private let factory: BackendFactory
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private let scratchDir: URL
    @ObservationIgnored private var backends: [String: MachineBackend] = [:]
    @ObservationIgnored private var connections: [String: MachineConnection] = [:]
    @ObservationIgnored private var consumers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var expiry: [String: Date] = [:]
    @ObservationIgnored private var lastAction: [String: (source: ActionSource, action: DeliverAction, note: String?)] = [:]
    @ObservationIgnored private var largeItems: [String: OutboxItem] = [:]
    @ObservationIgnored private let uploadState = UploadState()
    @ObservationIgnored public let notices = NoticeBatcher()

    public init(settings: SettingsModel, list: SessionListModel, received: ReceivedModel, clipboard: any Clipboard,
                factory: @escaping BackendFactory, scratchDir: URL = FileManager.default.temporaryDirectory,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.settings = settings
        self.list = list
        self.received = received
        self.clipboard = clipboard
        self.factory = factory
        self.scratchDir = scratchDir
        self.clock = clock
    }

    // MARK: machines

    /// Starts a connection for every machine in the settings.
    /// `connect: false` only builds the backends (actions work, nothing is watched): tests and
    /// the screenshot mode set the list by hand.
    public func start(connect: Bool = true) {
        list.setMachines(settings.machines)
        for m in settings.machines { attach(m, connect: connect) }
    }

    public func stop() async {
        for (_, t) in consumers { t.cancel() }
        for (_, c) in connections { await c.stop() }
        consumers = [:]
        connections = [:]
        backends = [:]
    }

    /// Applies a change of the machine list or of the folder for received files.
    public func settingsChanged() async {
        let wanted = Set(settings.machines)
        for m in Array(backends.keys) where !wanted.contains(m) { await detach(m) }
        list.setMachines(settings.machines)
        for m in settings.machines { attach(m, connect: true) }
    }

    /// Reconnects everything, e.g. after the receive folder changed.
    public func restartAll() async {
        for m in Array(backends.keys) { await detach(m) }
        start()
    }

    private func detach(_ m: String) async {
        consumers[m]?.cancel()
        consumers[m] = nil
        await connections[m]?.stop()
        connections[m] = nil
        backends[m] = nil
    }

    private func attach(_ m: String, connect: Bool = true) {
        let backend = backends[m] ?? factory(m, settings)
        backends[m] = backend
        guard connect, connections[m] == nil else { return }
        let conn = backend.makeConnection { [weak self] items in
            Task { @MainActor in self?.announceLarge(items, machine: m) }
        }
        connections[m] = conn
        consumers[m] = Task { [weak self] in
            await conn.start()
            for await e in conn.events {
                guard let self else { return }
                self.handle(e, machine: m)
            }
        }
    }

    /// Items above the auto-download limit announced by the connection of machine `m`. They are
    /// kept under (m, id) whatever machine the payload names.
    func announceLarge(_ items: [OutboxItem], machine m: String) {
        for var i in items {
            i.machine = m
            received.announcePending(i, machine: m)
            largeItems[ReceivedEntry.key(m, i.id)] = i
        }
    }

    func handle(_ e: MachineEvent, machine m: String) {
        switch e {
        case let .state(s):
            // with a cache the rows and their age stay as they are while a new attempt runs
            if case .connecting = s, list.machine(m)?.updatedAt == nil,
               list.machine(m)?.status != .installing, list.machine(m)?.status != .setupQuestion {
                list.update(m) { $0.status = .connecting }
            }
        case .hello:
            list.update(m) { $0.status = .connected }
        case let .sessions(sessions, at):
            list.setSessions(m, sessions, at: at)
        case let .received(f):
            received.didReceive(f)
            if !f.duplicate {
                notices.add(f, at: clock())
                onReceivedFile?(f)
            }
        case let .receiveFailed(id, error):
            received.fail(ReceivedEntry.key(m, id), ErrorReason.translate(error))
        case let .disconnected(why):
            guard why != "stopped" else { return }
            list.update(m) { st in
                if st.status == .installing || st.status == .setupQuestion { return }
                if why.contains("helper missing") {
                    st.status = .noHelper
                } else if why.contains("helper outdated: ") {
                    st.status = .helperOld(version: String(why.components(separatedBy: "helper outdated: ").last ?? ""))
                } else {
                    var r = why
                    if r.hasPrefix("ssh: ") { r.removeFirst(5) }
                    st.status = .offline(reason: ErrorReason.translate(r))
                }
            }
        }
    }

    /// "Опитай пак": a new connection at once (design §4).
    public func retry(_ machine: String) async {
        guard backends[machine] != nil else { return }
        await detach(machine)
        list.update(machine) { $0.status = .connecting }
        attach(machine)
    }

    /// "Инсталирай" / "Обнови": upload the bundled helper, then ask about `sessiondrop setup`.
    public func install(_ machine: String) async {
        guard let b = backends[machine] else { return }
        list.update(machine) { $0.status = .installing }
        do {
            _ = try await b.install()
            list.update(machine) { $0.status = .setupQuestion }
        } catch {
            list.update(machine) { $0.status = .offline(reason: ErrorReason.describe(error)) }
        }
    }

    /// "Изпълни" / "Не сега" on the setup question.
    public func answerSetup(_ machine: String, run: Bool) async {
        if run, let b = backends[machine] {
            do { try await b.runSetup() } catch {
                list.update(machine) { $0.status = .offline(reason: ErrorReason.describe(error)) }
                return
            }
        }
        await retry(machine)
    }

    // MARK: row actions

    public func feedback(for rowID: String) -> RowFeedback? { feedback[rowID] }

    private func setFeedback(_ id: String, _ f: RowFeedback?) {
        guard let f else {
            feedback[id] = nil
            expiry[id] = nil
            return
        }
        feedback[id] = f
        expiry[id] = f.lifetime.map { clock().addingTimeInterval($0) }
        if f.progress == nil, !f.busy { announcement = f.text }
    }

    /// Clears results whose time is up (called about once a second while the popover is open).
    public func tick(now: Date? = nil) {
        let t = now ?? clock()
        for (id, until) in expiry where until <= t { setFeedback(id, nil) }
    }

    /// Enter, ⌘N, the buttons: "Постави" / "Изпрати" with the clipboard or the content waiting on the icon.
    public func activate(_ row: SessionRow, action: DeliverAction, note: String? = nil) async {
        let source: ActionSource = pending.map { .content($0) } ?? .clipboard
        await perform(row, source: source, action: action, note: note)
        pending = nil
    }

    /// A drop on a row; ⌥ at the moment of the drop turns the default action around.
    public func drop(_ items: [DropItem], on row: SessionRow, optionHeld: Bool) async {
        // an earlier result in this row must not count as the result of this drop
        setFeedback(row.id, nil)
        switch DropClassifier.classify(items) {
        case let .failure(r):
            setFeedback(row.id, r.feedback)
        case let .success(content):
            let a = optionHeld ? DeliveryPlanner.other(settings.dropAction) : settings.dropAction
            await perform(row, source: .content(content), action: a, note: nil)
        }
        onDropFinished?(feedback[row.id])
    }

    /// A drop on the icon itself: the content waits for a session (design §6). Returns false when it
    /// is rejected (the bar is not shown, the popover shows nothing for the icon).
    @discardableResult
    public func drop(_ items: [DropItem]) -> DropRejection? {
        switch DropClassifier.classify(items) {
        case let .failure(r):
            announcement = r.feedback.text
            return r
        case let .success(c):
            pending = c
            tab = .sessions
            announcement = c.barText
            return nil
        }
    }

    public func cancelPending() { pending = nil }

    /// "Опитай пак" in a row with an error.
    public func retryLast(_ row: SessionRow) async {
        guard let l = lastAction[row.id] else { return }
        await perform(row, source: l.source, action: l.action, note: l.note)
    }

    func perform(_ row: SessionRow, source: ActionSource, action: DeliverAction, note: String?) async {
        guard let backend = backends[row.machine] else { return }
        lastAction[row.id] = (source, action, note)
        noteRowID = nil
        list.touch(row)
        uploadState.reset(total: Self.fileSizes(source))
        let fileCount = Self.fileCount(source)
        let total = Self.fileSizes(source).reduce(0, +)
        let firstName: String
        if case let .content(.files(urls)) = source, let f = urls.first { firstName = f.lastPathComponent } else { firstName = "" }
        setFeedback(row.id, fileCount > 0 && total > 1_000_000
                    ? .uploading(name: firstName, index: 1, total: fileCount, fraction: 0) : .uploadingSmall)
        let state = uploadState
        let id = row.id
        let observed = backend.observedHelper { [weak self] up in
            let progress = state.update(up)
            guard let self, let progress else { return }
            Task { @MainActor in
                if progress.big {
                    self.setFeedback(id, .uploading(name: progress.name, index: progress.index, total: progress.total,
                                                    fraction: progress.fraction))
                }
            }
        }
        let content: ClipboardContent?
        switch source {
        case .clipboard: content = nil
        case let .content(c): content = c.clipboardContent
        }
        let cb: any Clipboard = content.map { PendingClipboard(content: $0, real: clipboard) } ?? clipboard
        let actions = Actions(helper: observed, clipboard: cb, scratchDir: scratchDir, template: settings.helperTemplate, now: clock)
        do {
            let r = try await actions.paste(session: row.session.key, action: action, note: note)
            setFeedback(row.id, .from(result: r))
        } catch {
            setFeedback(row.id, .from(error: error))
        }
    }

    static func fileSizes(_ s: ActionSource) -> [Int64] {
        guard case let .content(.files(urls)) = s else { return [] }
        return urls.map { (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int64) ?? 0 }
    }

    static func fileCount(_ s: ActionSource) -> Int { fileSizes(s).count }

    // MARK: keyboard (design §5)

    /// Enter / ⌥Enter in the popover.
    public func enter(option: Bool) async {
        guard let r = list.selectedRow else { return }
        await activate(r, action: option ? .send : .paste)
    }

    /// ⌘N / ⌥⌘N.
    public func shortcut(_ n: Int, option: Bool) async {
        guard let r = list.row(shortcut: n) else { return }
        await activate(r, action: option ? .send : .paste)
    }

    public func escape() -> EscapeOutcome {
        if noteRowID != nil {
            noteRowID = nil
            return .closedNoteField
        }
        if list.query.isEmpty, pending != nil {
            pending = nil
            return .cancelledPending
        }
        if !list.query.isEmpty {
            list.query = ""
            return .clearedSearch
        }
        return .closePopover
    }

    // MARK: popover life cycle

    /// `fromDrag`: the popover was opened by a drag over the icon: "Сесии" is shown (design §1).
    public func popoverDidOpen(fromDrag: Bool = false) {
        popoverOpen = true
        if fromDrag { tab = .sessions }
        list.refreshClock()
        list.selectFirst()
    }

    public func popoverDidClose() {
        popoverOpen = false
        if tab == .received { received.markAllSeen() }
        pending = nil
        noteRowID = nil
        list.query = ""
        for (id, f) in feedback where f.clearsOnClose { setFeedback(id, nil) }
    }

    /// New items stay bold while "Получени" is shown; leaving the tab or closing the popover marks them seen.
    public func selectTab(_ t: PopoverTab) {
        if tab == .received, t != .received { received.markAllSeen() }
        tab = t
    }

    /// Silent retry for machines waiting in backoff when the popover opens (design §4).
    public func retryBackedOff() async {
        for m in list.machines {
            if case .offline = m.status { await retry(m.name) }
        }
    }

    // MARK: received files

    /// "Свали" on an item above the auto-download limit. `id` is the entry key (machine/id); the
    /// download goes through the backend of the machine that announced the item.
    public func download(_ id: String) async {
        guard let e = received.entry(id), let item = largeItems[id] ?? Self.outboxItem(e),
              let backend = backends[e.machine] else { return }
        received.startDownload(id)
        do {
            let f = try await backend.download(item)
            received.didReceive(f)
            if !f.duplicate { onReceivedFile?(f) }
        } catch {
            received.fail(id, ErrorReason.describe(error))
        }
    }

    static func outboxItem(_ e: ReceivedEntry) -> OutboxItem? {
        OutboxItem(id: e.itemID, session: e.sessionKey, sessionName: e.sessionName, machine: e.machine, name: e.name,
                   size: e.size, sha256: "", note: e.note)
    }

    // MARK: test and screenshot support

    /// Test hook: set a result as if an action had finished.
    public func showFeedback(_ f: RowFeedback, for rowID: String) { setFeedback(rowID, f) }
}

/// Upload progress shared between the transport callback (any thread) and the model.
final class UploadState: @unchecked Sendable {
    struct Progress {
        var name: String
        var index: Int
        var total: Int
        var fraction: Double
        var big: Bool
    }

    private let lock = NSLock()
    private var sizes: [Int64] = []
    private var done: Int64 = 0
    private var started = 0

    func reset(total: [Int64]) {
        lock.withLock {
            sizes = total
            done = 0
            started = 0
        }
    }

    /// Returns what to show when an upload starts; nil when one ends (its bytes count as done).
    func update(_ up: (name: String, size: Int64)?) -> Progress? {
        lock.withLock {
            guard let up else {
                if started > 0, started <= sizes.count { done += sizes[started - 1] }
                return nil
            }
            started += 1
            let total = sizes.reduce(0, +)
            return Progress(name: up.name, index: started, total: sizes.count,
                            fraction: total > 0 ? Double(done) / Double(total) : 0, big: total > 1_000_000)
        }
    }
}
