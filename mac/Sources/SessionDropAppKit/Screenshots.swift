import AppKit
import SessionDropCore
import SwiftUI

/// `--screenshot-states <dir> --replay <jsonl>`: renders the states of docs/design.md §10 from the
/// running app (light and dark) and exits 0; a failure exits non-zero.
///
/// Every session, delivery result, held flag, upload error and fetch error comes from the recorded
/// helper stream (mac/Fixtures/recorded). The sessions are distinct recorded sessions with their
/// own keys. The second machine is only shown as unreachable, with the text of a real ssh failure
/// recorded for an alias that does not exist. Which states are not rendered, and why, is in
/// `index.txt` (and docs/screens/README.md).
@MainActor
enum Screenshots {
    static let missingAlias = "sessiondrop-no-such-host"

    static func run(into dir: URL, replay: URL?) {
        Task { @MainActor in
            do {
                guard let replay else { throw SessionDropError.usage("--screenshot-states needs --replay <jsonl>") }
                let fixture = try ReplayFixture(contentsOf: replay)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var index: [String] = []
                for s in try scenarios(fixture) {
                    for dark in [false, true] {
                        let name = "\(s.name)-\(dark ? "dark" : "light").png"
                        let url = dir.appendingPathComponent(name)
                        if let makeWindow = s.window {
                            try await render(window: try await makeWindow(), dark: dark, scrollToEnd: s.scrollToEnd, to: url)
                        } else {
                            let (view, width) = try await s.make()
                            try await render(view, width: width, dark: dark, to: url)
                        }
                    }
                    index.append("\(s.name)\t\(s.about)")
                }
                index.append(contentsOf: skipped.map { "OWNER-CHECKLIST \($0)" })
                try index.joined(separator: "\n").appending("\n").write(to: dir.appendingPathComponent("index.txt"),
                                                                       atomically: true, encoding: .utf8)
                print("screenshots: \(index.count - skipped.count) states in \(dir.path)")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("screenshot-states: \(error)\n".utf8))
                exit(1)
            }
        }
    }

    /// States that cannot come from a real response or need a person (README.md says why).
    static let skipped = [
        "47-notification: system notification, needs a person at the Mac",
        "48-status-item-drag-enter: needs a real drag onto the menu-bar icon (ADR-0003)",
        "06-row-states remote row: Remote Control is disabled by organization policy on devbox, no recorded remote session",
    ]

    struct Scenario {
        var name: String
        var about: String
        var make: @MainActor () async throws -> (AnyView, CGFloat)
        /// A real window (the settings window as `openSettings()` makes it) instead of a bare view.
        var window: (@MainActor () async throws -> NSWindow)?
        /// Scroll the window's content to its end before the shot (the template section is last).
        var scrollToEnd = false
    }

    // MARK: recorded data

    static func session(_ f: ReplayFixture, _ name: String, state: String? = nil) throws -> Session {
        guard let s = f.allSessionVersions.first(where: { $0.name == name && (state == nil || $0.state == state) }) else {
            throw SessionDropError.local("replay has no session \(name) in state \(state ?? "any")")
        }
        return s
    }

    /// The file a recorded `recv` uploaded, written back under its recorded name.
    static func recordedFile(_ f: ReplayFixture, label: String) throws -> URL {
        guard let c = f.call(labelled: label), let data = c.input,
              let i = c.args.firstIndex(of: "--name"), i + 1 < c.args.count else {
            throw SessionDropError.local("replay has no recorded upload \(label)")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sessiondrop-shots-in-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(c.args[i + 1])
        try data.write(to: url)
        return url
    }

    static func sshFailure(_ f: ReplayFixture) throws -> String {
        guard let c = f.call(labelled: "ssh-unreachable"), c.status != 0 else {
            throw SessionDropError.local("replay has no recorded ssh failure")
        }
        return c.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: models

    struct Unreachable: Transport {
        var text: String
        func run(_ commandLine: String, input: ProcessInput, output: ProcessOutput) async throws -> ProcessResult {
            throw SessionDropError.connection(text)
        }
        func stream(_ commandLine: String) throws -> LineStream { throw SessionDropError.connection(text) }
    }

    static func freshModel(_ f: ReplayFixture, clipboard: ClipboardContent = .text("текст от clipboard-а"),
                           machines: [String] = ["devbox"]) -> AppModel {
        let suite = "sessiondrop-shots-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let settings = SettingsModel(defaults: defaults)
        for m in machines where !settings.machines.contains(m) { try? settings.addMachine(m) }
        for m in settings.machines where !machines.contains(m) { settings.removeMachine(m) }
        // shown in the settings screenshots: an example path, not the runner's home
        settings.setReceiveFolder("/Users/dev/Downloads/SessionDrop")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sessiondrop-shots-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let down = (try? sshFailure(f)) ?? "ssh: unreachable"
        let m = AppModel(settings: settings, list: SessionListModel(), received: ReceivedModel(),
                         clipboard: FakeClipboard(clipboard), factory: { name, _ in
                             if name == missingAlias {
                                 return MachineBackend(name: name, transport: Unreachable(text: down), bundle: nil,
                                                       receiveRoot: root, ledger: nil)
                             }
                             return MachineBackends.replay(name: name, fixture: f, receiveRoot: root, ledgerDir: nil)
                         })
        m.start(connect: false)
        return m
    }

    static func put(_ m: AppModel, _ machine: String, _ sessions: [Session], status: MachineStatus = .connected,
                    age: TimeInterval = 5) {
        m.list.update(machine) { $0.status = status }
        m.list.setSessions(machine, sessions, at: Date().addingTimeInterval(-age))
    }

    /// The machine that cannot be reached, with the text of the recorded ssh failure.
    static func putUnreachable(_ m: AppModel, _ f: ReplayFixture) throws {
        m.list.update(missingAlias) { $0.status = .offline(reason: ErrorReason.translate(
            ((try? sshFailure(f)) ?? "").replacingOccurrences(of: "ssh: ", with: ""))) }
    }

    static func popover(_ m: AppModel, drag: DragState? = nil) -> (AnyView, CGFloat) {
        m.popoverDidOpen()
        return (AnyView(PopoverRootView(model: m, drag: drag ?? DragState(), actions: PopoverActions())), PopoverRootView.width)
    }

    /// Connects through the replay (and, for the unreachable alias, through its real failure) and
    /// waits for the machine states; used by the received and settings states.
    static func connected(_ f: ReplayFixture, machines: [String], waitForFiles: Bool) async throws -> AppModel {
        let m = freshModel(f, machines: machines)
        m.start(connect: true)
        let end = Date().addingTimeInterval(25)
        func ready() -> Bool {
            let devbox = m.list.machine("devbox")?.status == .connected
            let alias: Bool
            if machines.contains(missingAlias), case .offline? = m.list.machine(missingAlias)?.status { alias = true }
            else { alias = !machines.contains(missingAlias) }
            let files = !waitForFiles || (m.received.entries.filter { $0.status == .done }.count >= 2
                                          && m.received.entries.contains { $0.name == "big.bin" })
            return devbox && alias && files
        }
        while Date() < end, !ready() { try await Task.sleep(nanoseconds: 50_000_000) }
        guard ready() else { throw SessionDropError.local("the replay did not reach the expected machine states") }
        await m.stop()
        return m
    }

    // MARK: scenarios

    static func scenarios(_ f: ReplayFixture) throws -> [Scenario] {
        let sIdle = try session(f, "sessiondrop-e2e-rec", state: "idle")
        let sBusy = try session(f, "sessiondrop-e2e-busy", state: "busy")
        let sWait = try session(f, "sessiondrop-e2e-wait", state: "waiting")
        let bIdle = try session(f, "sessiondrop-e2e-rec-b", state: "idle")
        let bgBusy = try session(f, "sessiondrop-e2e-rec-bg", state: "busy")
        let bgUnknownState = try session(f, "sessiondrop-e2e-rec-bg", state: "unknown")
        let bgU = try session(f, "sessiondrop-e2e-bg-u", state: "busy")
        let xC = try session(f, "sessiondrop-e2e-bg-c")
        var gone = sIdle
        gone.key = "s_000000" // the key a recorded deliver answered "no session" for
        let rowIdle = { SessionRow(machine: "devbox", session: sIdle) }
        var out: [Scenario] = []

        func add(_ name: String, _ about: String, _ make: @escaping @MainActor () async throws -> (AnyView, CGFloat)) {
            out.append(Scenario(name: name, about: about, make: make))
        }
        func addWindow(_ name: String, _ about: String, scrollToEnd: Bool = false,
                       _ make: @escaping @MainActor () async throws -> NSWindow) {
            out.append(Scenario(name: name, about: about, make: { throw SessionDropError.local("window scenario") }, window: make,
                                scrollToEnd: scrollToEnd))
        }
        func base(_ extra: [Session] = []) -> AppModel {
            let m = freshModel(f)
            put(m, "devbox", [sIdle, sBusy, sWait] + extra)
            return m
        }

        add("01-sessions-default", "design §10.1: idle, busy, waiting, collapsed Фонови (2)") {
            popover(base([bgBusy, bgU]))
        }
        add("02-sessions-two-machines", "design §10.2: devbox, and a second machine that cannot be reached (real ssh failure)") {
            let m = freshModel(f, machines: ["devbox", missingAlias])
            put(m, "devbox", [sIdle, sBusy])
            try putUnreachable(m, f)
            return popover(m)
        }
        add("03-background-expanded", "design §10.3: numbers 1…3") {
            let m = freshModel(f)
            put(m, "devbox", [sIdle, bgBusy, bgU])
            m.list.toggleBackground("devbox")
            return popover(m)
        }
        add("04-search-active", "design §10.4: search \"rec\" finds interactive and background sessions") {
            let m = freshModel(f)
            put(m, "devbox", [sIdle, bIdle, bgBusy, sBusy])
            m.list.query = "rec"
            return popover(m)
        }
        add("05-search-empty", "design §10.4: no matches") {
            let m = base()
            m.list.query = "zzzz"
            return popover(m)
        }
        add("06-row-states", "design §10.5: idle, busy, waiting with waitingFor, and unknown (background group)") {
            let m = freshModel(f)
            put(m, "devbox", [sIdle, sBusy, sWait, bgUnknownState])
            m.list.toggleBackground("devbox")
            return popover(m)
        }
        add("07-level-words", "design §10.6: в реда за въвеждане, като съобщение, само clipboard") {
            let m = freshModel(f)
            put(m, "devbox", [sIdle, sWait, xC])
            m.list.toggleBackground("devbox")
            return popover(m)
        }
        add("08-level-held", "design §10.7: чака одобрение, може да чака одобрение, сесията чака отговор") {
            let m = freshModel(f)
            m.settings.dropAction = .send
            put(m, "devbox", [bIdle, sWait, bgU])
            m.list.toggleBackground("devbox")
            return popover(m)
        }
        add("09-selected-row-keyboard", "design §10.8: second row selected") {
            let m = base()
            m.list.moveSelection(1)
            return popover(m)
        }
        add("10-note-field", "design §10.9") {
            let m = base()
            m.noteRowID = rowIdle().id
            return popover(m)
        }
        add("11-drag-over-row", "design §10.10: Пусни: Постави") {
            let m = base()
            let d = DragState()
            d.targetRowID = rowIdle().id
            return popover(m, drag: d)
        }
        add("12-drag-over-row-option", "design §10.10: Пусни: Изпрати (⌥)") {
            let m = base()
            let d = DragState()
            d.targetRowID = rowIdle().id
            d.optionHeld = true
            return popover(m, drag: d)
        }
        add("13-pending-bar", "design §10.11: files") {
            let m = base()
            _ = m.drop((1...3).map { .fileURL(URL(fileURLWithPath: "/tmp/f\($0).txt")) })
            return popover(m)
        }
        add("13b-pending-bar-image", "design §10.11: image") {
            let m = base()
            _ = m.drop([.image(Data([0x89, 0x50, 0x4E, 0x47]))])
            return popover(m)
        }
        add("13c-pending-bar-text", "design §10.11: text") {
            let m = base()
            _ = m.drop([.text("текст")])
            return popover(m)
        }
        add("14-upload-progress", "design §10.12 (view state, no helper data)") {
            let m = base()
            m.showFeedback(.uploading(name: "report.txt", index: 2, total: 5, fraction: 0.42), for: rowIdle().id)
            return popover(m)
        }
        add("15-upload-small", "design §10.12 (view state, no helper data)") {
            let m = base()
            m.showFeedback(.uploadingSmall, for: rowIdle().id)
            return popover(m)
        }
        add("16-result-paste", "recorded a-paste-text") {
            let m = base()
            await m.activate(rowIdle(), action: .paste)
            return popover(m)
        }
        add("17-result-sent", "recorded a-send") {
            let m = base()
            await m.activate(rowIdle(), action: .send)
            return popover(m)
        }
        add("18-result-held-expected", "recorded c-send-held (headless session started with --dangerously-skip-permissions)") {
            let m = base([bgBusy])
            m.list.toggleBackground("devbox")
            await m.activate(SessionRow(machine: "devbox", session: bgBusy), action: .send)
            return popover(m)
        }
        add("19-result-held-unknown", "recorded u-send-held (claude -p without permission flags: inbound unknown)") {
            let m = base([bgU])
            m.list.toggleBackground("devbox")
            await m.activate(SessionRow(machine: "devbox", session: bgU), action: .send)
            return popover(m)
        }
        add("20-result-clipboard", "recorded x-recv + x-deliver-c (session caught before it has any delivery level)") {
            let m = freshModel(f, clipboard: .empty)
            put(m, "devbox", [sIdle, xC])
            m.list.toggleBackground("devbox")
            await m.drop([.fileURL(try recordedFile(f, label: "x-recv"))], on: SessionRow(machine: "devbox", session: xC),
                         optionHeld: false)
            return popover(m)
        }
        add("21-result-error", "recorded a-deliver-gone (the session ended after the list was drawn)") {
            let m = freshModel(f)
            put(m, "devbox", [gone, sBusy])
            await m.activate(SessionRow(machine: "devbox", session: gone), action: .paste)
            return popover(m)
        }
        add("22-result-partial", "recorded a-recv (ok) and a-recv-bad (real sha256 mismatch from the helper)") {
            let m = freshModel(f, clipboard: .empty)
            put(m, "devbox", [sIdle, sBusy])
            await m.drop([.fileURL(try recordedFile(f, label: "a-recv")), .fileURL(try recordedFile(f, label: "a-recv-bad"))],
                         on: rowIdle(), optionHeld: false)
            return popover(m)
        }
        add("23-result-folder", "folder drop, real code path") {
            let m = base()
            await m.drop([.fileURL(FileManager.default.temporaryDirectory)], on: rowIdle(), optionHeld: false)
            return popover(m)
        }
        add("24-result-clipboard-empty", "empty clipboard, real code path") {
            let m = freshModel(f, clipboard: .empty)
            put(m, "devbox", [sIdle, sBusy, sWait])
            await m.activate(rowIdle(), action: .paste)
            return popover(m)
        }

        // machines and errors
        add("25-no-machines", "design §4") { popover(freshModel(f, machines: [])) }
        add("26-connecting", "design §4") { popover(freshModel(f)) }
        add("27-no-connection-no-cache", "design §4: the real ssh failure of the missing alias") {
            let m = freshModel(f, machines: [missingAlias])
            try putUnreachable(m, f)
            return popover(m)
        }
        add("28-no-connection-stale", "design §4: cached rows, age 3 min") {
            let m = freshModel(f)
            put(m, "devbox", [sIdle, sBusy], status: .offline(reason: "Връзката изтече"), age: 180)
            return popover(m)
        }
        add("29-no-helper", "design §4") {
            let m = freshModel(f)
            m.list.update("devbox") { $0.status = .noHelper }
            return popover(m)
        }
        add("30-helper-old", "design §4") {
            let m = freshModel(f)
            m.list.update("devbox") { $0.status = .helperOld(version: f.helperVersion) }
            return popover(m)
        }
        add("31-installing-helper", "design §4") {
            let m = freshModel(f)
            m.list.update("devbox") { $0.status = .installing }
            return popover(m)
        }
        add("32-setup-question", "design §4") {
            let m = freshModel(f)
            m.list.update("devbox") { $0.status = .setupQuestion }
            return popover(m)
        }
        add("33-no-sessions", "design §4") {
            let m = freshModel(f)
            put(m, "devbox", [])
            return popover(m)
        }
        add("34-mixed-machines", "design §4: devbox connected, a second machine unreachable") {
            let m = freshModel(f, machines: ["devbox", missingAlias])
            put(m, "devbox", [sIdle, sBusy, sWait])
            try putUnreachable(m, f)
            return popover(m)
        }

        // received
        add("35-received-empty", "design §7") {
            let m = freshModel(f)
            m.selectTab(.received)
            return popover(m)
        }
        add("36-received-grouped", "two sessions sent files; fetched through the recorded responses; new items bold") {
            let m = try await connected(f, machines: ["devbox"], waitForFiles: true)
            m.selectTab(.received)
            return popover(m)
        }
        func bigItem() throws -> OutboxItem {
            guard let i = f.outboxItems.first(where: { $0.name == "big.bin" }) else { throw SessionDropError.local("no big.bin in the replay") }
            return i
        }
        add("37-received-large-pending", "only big.bin (105 MB, recorded outbox item): waits for Свали") {
            let m = freshModel(f)
            m.received.announcePending(try bigItem(), machine: "devbox")
            m.selectTab(.received)
            return popover(m)
        }
        add("38-received-downloading", "big.bin while downloading (view state)") {
            let m = freshModel(f)
            let i = try bigItem()
            m.received.announcePending(i, machine: "devbox")
            m.received.startDownload(ReceivedEntry.key("devbox", i.id))
            m.selectTab(.received)
            return popover(m)
        }
        add("39-received-error", "recorded a-fetch-big-missing: the real fetch error of the helper") {
            let m = freshModel(f)
            let i = try bigItem()
            m.received.announcePending(i, machine: "devbox")
            m.selectTab(.received)
            await m.download(ReceivedEntry.key("devbox", i.id))
            return popover(m)
        }
        add("40-received-tab-badge", "two unseen items: Получени (2) while Сесии is shown") {
            let m = freshModel(f)
            put(m, "devbox", [sIdle, sBusy])
            let items = f.outboxItems.filter { $0.name == "big.bin" || $0.name == "notes.md" }
            for i in items.prefix(2) { m.received.announcePending(i, machine: "devbox") }
            m.tab = .sessions
            return popover(m)
        }

        // settings, with the machine states of a real replay connection, in the window openSettings() makes
        func settings(_ name: String, _ about: String, scrolled: Bool = false,
                      _ tweak: @escaping @MainActor (AppModel) -> Void = { _ in }) {
            addWindow(name, about + (scrolled ? " (real settings window, scrolled to the end)" : " (real settings window)"),
                      scrollToEnd: scrolled) {
                let m = try await connected(f, machines: ["devbox", missingAlias], waitForFiles: false)
                tweak(m)
                return AppRuntime.makeSettingsWindow(model: m, loginItem: SystemLoginItem())
            }
        }
        settings("41-settings-machines", "design §10.17: devbox Свързана, the missing alias Няма връзка")
        settings("42-settings-drop-hotkey", "design §10.17: Изпрати as the drop action") { $0.settings.dropAction = .send }
        settings("43-settings-received-general", "design §10.17: launch at login on") { $0.settings.launchAtLogin = true }
        settings("44-settings-template", "design §10.17: a saved template", scrolled: true) {
            $0.settings.setTemplate("[SessionDrop] Ето: {files} {note}")
        }
        settings("45-settings-template-error", "design §10.17", scrolled: true) { $0.settings.setTemplate("Файлове: {files}") }
        settings("46-settings-hotkey-conflict", "design §10.17") { $0.settings.hotkeyConflict = true }
        return out
    }

    // MARK: rendering

    /// Draws `view` in an off-screen key window with the given appearance and writes a PNG.
    static func render(_ view: AnyView, width: CGFloat, dark: Bool, to url: URL) async throws {
        let host = NSHostingView(rootView: AnyView(view.background(Color(nsColor: .windowBackgroundColor))))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        let win = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        win.contentView = host
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            let h = max(host.fittingSize.height, 100)
            win.setContentSize(NSSize(width: width, height: h))
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw SessionDropError.local("cannot render \(url.lastPathComponent)")
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw SessionDropError.local("cannot encode \(url.lastPathComponent)")
        }
        try png.write(to: url)
        win.orderOut(nil)
    }

    /// Shows `win` as the app would and writes its content view at the window's own size. A window
    /// without room for its content fails the run (v0.1.0 shipped a 520x32 settings window: the
    /// bare-view render above sizes itself to the content and could not show that).
    static func render(window win: NSWindow, dark: Bool, scrollToEnd: Bool = false, to url: URL) async throws {
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        NSApp.activate(ignoringOtherApps: true)
        win.center()
        win.makeKeyAndOrderFront(nil)
        for _ in 0..<3 {
            win.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        guard let host = win.contentView else { throw SessionDropError.local("no content view for \(url.lastPathComponent)") }
        host.layoutSubtreeIfNeeded()
        let size = win.contentLayoutRect.size
        guard size.height >= 400, size.width >= 500 else {
            throw SessionDropError.local("\(url.lastPathComponent): window content is \(Int(size.width))x\(Int(size.height))")
        }
        if scrollToEnd {
            try scrollContentToEnd(host, name: url.lastPathComponent)
            for _ in 0..<2 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw SessionDropError.local("cannot render \(url.lastPathComponent)")
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw SessionDropError.local("cannot encode \(url.lastPathComponent)")
        }
        try png.write(to: url)
        win.orderOut(nil)
    }

    /// Scrolls the tallest scroll view inside `root` to its end, as the owner would with the window
    /// at this size; fails when the window has no scroll view at all.
    static func scrollContentToEnd(_ root: NSView, name: String) throws {
        var all: [NSScrollView] = []
        func walk(_ v: NSView) {
            if let s = v as? NSScrollView { all.append(s) }
            for c in v.subviews { walk(c) }
        }
        walk(root)
        let heights: [CGFloat] = all.map { $0.documentView?.frame.height ?? 0 }
        guard let i = heights.indices.max(by: { heights[$0] < heights[$1] }), let doc = all[i].documentView else {
            throw SessionDropError.local("\(name): no scroll view in the window")
        }
        let sv = all[i]
        let clip = sv.contentView
        let docHeight: CGFloat = doc.frame.height
        let visible: CGFloat = clip.bounds.height
        // everything fits (a taller screen): the end is already visible
        guard docHeight > visible + 1 else { return }
        let y: CGFloat = doc.isFlipped ? docHeight - visible : 0
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        sv.reflectScrolledClipView(clip)
    }
}
