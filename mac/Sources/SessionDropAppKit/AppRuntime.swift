import AppKit
import SessionDropCore
import SwiftUI

/// Command line of the app: `--replay <jsonl>`, `--screenshot-states <dir>` (plan-phase-3 contract).
public struct LaunchOptions: Equatable {
    public var replay: URL?
    public var screenshotDir: URL?

    public init(replay: URL? = nil, screenshotDir: URL? = nil) {
        self.replay = replay
        self.screenshotDir = screenshotDir
    }

    public static func parse(_ args: [String]) -> LaunchOptions {
        var o = LaunchOptions()
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--replay" where i + 1 < args.count:
                o.replay = URL(fileURLWithPath: args[i + 1]); i += 1
            case "--screenshot-states" where i + 1 < args.count:
                o.screenshotDir = URL(fileURLWithPath: args[i + 1]); i += 1
            default: break
            }
            i += 1
        }
        return o
    }
}

/// Status item + popover (design §0): the icon is a drag destination, the popover is created once
/// and kept alive so it opens from the cache without waiting for the network.
@MainActor
public final class StatusItemController: NSObject, NSPopoverDelegate {
    public let model: AppModel
    public let drag = DragState()
    public let statusItem: NSStatusItem
    public let popover = NSPopover()
    public let overlay: DropOverlayView
    public let iconHandler: IconDropHandler
    let hosting: PopoverHostingView
    private var closeTimer: Timer?
    private(set) var openedByDrag = false
    private var pointerInPopover = false
    /// Modifier keys as the hardware reports them; tests replace it.
    public var rawModifiers: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }
    /// How long a drag-opened popover waits after the drag left it (design §6).
    var dragCloseDelay: TimeInterval = 1.5
    /// How long a drag-opened popover stays after a drop that reached the session (design §6).
    var deliveredCloseDelay: TimeInterval = 1.5
    private var deliveredTimer: Timer?
    private var deliveredPointer: NSPoint?
    /// Where the pointer is on screen; tests replace it.
    var pointerLocation: () -> NSPoint = { NSEvent.mouseLocation }
    private var latch = OptionLatch()
    private var modifierTimer: Timer?
    let approach = DragApproachMonitor()

    public init(model: AppModel, actions: PopoverActions) {
        self.model = model
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        overlay = DropOverlayView(frame: .zero)
        iconHandler = IconDropHandler(model: model)
        var onHeight: (CGFloat) -> Void = { _ in }
        let root = PopoverRootView(model: model, drag: drag, actions: actions, onHeight: { onHeight($0) })
        hosting = PopoverHostingView(rootView: root)
        super.init()
        hosting.model = model
        hosting.drag = drag
        let vc = NSViewController()
        vc.view = hosting
        popover.contentViewController = vc
        // Not .transient: that closes on any click outside, e.g. in Finder when the owner goes to pick
        // the file to drag in (ADR-0004). The app closes it: Esc, the icon, the hotkey, the drag timer.
        // https://developer.apple.com/documentation/appkit/nspopover/behavior-swift.enum/applicationdefined
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self
        popover.contentSize = NSSize(width: PopoverRootView.width, height: 260)
        onHeight = { [weak self] h in self?.popover.contentSize = NSSize(width: PopoverRootView.width, height: h) }

        if let b = statusItem.button {
            b.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: "SessionDrop")
            b.image?.isTemplate = true
            b.target = self
            b.action = #selector(toggle)
            overlay.frame = b.bounds
            overlay.autoresizingMask = [.width, .height]
            overlay.handler = iconHandler
            b.addSubview(overlay)
        }
        iconHandler.openPopover = { [weak self] fromDrag in self?.show(fromDrag: fromDrag) }
        iconHandler.scheduleClose = { [weak self] in self?.scheduleDragClose() }
        hosting.onDragEntered = { [weak self] in
            self?.pointerInPopover = true
            self?.closeTimer?.invalidate()
            self?.cancelDeliveredClose()
        }
        hosting.onPointerMoved = { [weak self] in self?.pointerMoved() }
        model.onDropFinished = { [weak self] f in self?.dropFinished(f) }
        hosting.onDragExited = { [weak self] in self?.pointerInPopover = false; self?.scheduleDragClose() }
        hosting.modifierProvider = { [weak self] in self?.effectiveModifiers() ?? [] }
        approach.iconFrame = { [weak self] in self?.statusItem.button?.window?.frame }
        approach.onAction = { [weak self] in self?.dragApproach($0) }
    }

    /// Starts watching for drags that come towards the icon (not in tests).
    public func startDragApproach() { approach.start() }

    /// The modifiers a drop sees: ⌥ held since the hotkey opened the popover does not count.
    func effectiveModifiers() -> NSEvent.ModifierFlags {
        var f = rawModifiers()
        if !latch.effective(optionHeld: f.contains(.option)) { f.remove(.option) }
        return f
    }

    /// The global hotkey: open, or close when open.
    public func hotkeyPressed() {
        if popover.isShown { close() } else { show(fromDrag: false, viaHotkey: true) }
    }

    /// Reads the modifier keys while ⌥ from the hotkey is latched: no key-event monitor (that would
    /// need Accessibility), `NSEvent.modifierFlags` is the current hardware state.
    /// https://developer.apple.com/documentation/appkit/nsevent/modifierflags-swift.type.property
    func pollModifiers() {
        _ = effectiveModifiers()
        if !latch.latched || !popover.isShown {
            modifierTimer?.invalidate()
            modifierTimer = nil
        }
    }

    /// What the drag-approach detector decided (ADR-0004).
    func dragApproach(_ action: DragApproach.Action) {
        switch action {
        case .none:
            break
        case .open:
            // the drag came back while the 1.5 s close was pending: keep the popover
            closeTimer?.invalidate()
            cancelDeliveredClose()
            if !popover.isShown { show(fromDrag: true) }
        case .left, .ended:
            scheduleDragClose()
        }
    }

    @objc func toggle() {
        if popover.isShown { close() } else { show(fromDrag: false) }
    }

    /// Opens the popover; also the target of the hotkey and of `applicationShouldHandleReopen`.
    public func show(fromDrag: Bool, viaHotkey: Bool = false) {
        guard let b = statusItem.button else { return }
        closeTimer?.invalidate()
        if !popover.isShown {
            openedByDrag = fromDrag
            pointerInPopover = false
            latch.engage(optionHeld: viaHotkey && rawModifiers().contains(.option))
            if latch.latched {
                modifierTimer?.invalidate()
                modifierTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.pollModifiers() }
                }
            }
            DragLog.event(fromDrag ? "popover open-by-drag" : (viaHotkey ? "popover open-by-hotkey" : "popover open"))
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    public func close() {
        closeTimer?.invalidate()
        cancelDeliveredClose()
        popover.performClose(nil)
    }

    public func popoverDidClose(_ notification: Notification) {
        openedByDrag = false
        cancelDeliveredClose()
        latch.reset()
        modifierTimer?.invalidate()
        modifierTimer = nil
        model.popoverDidClose()
    }

    /// A drop on a row finished. Only a popover that the drag opened closes, and only when the content
    /// reached the session: "only the clipboard", a held message and errors stay readable (design §6).
    func dropFinished(_ f: RowFeedback?) {
        guard openedByDrag, popover.isShown, f?.delivered == true else { return }
        cancelDeliveredClose()
        deliveredPointer = pointerLocation()
        DragLog.event("popover close-after-delivery scheduled")
        deliveredTimer = Timer.scheduledTimer(withTimeInterval: deliveredCloseDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.deliveredTimer != nil else { return }
                DragLog.event("popover close-after-delivery")
                self.close()
            }
        }
    }

    /// The pointer moved over the popover: the owner is still working in it, keep it open. Moves under
    /// 3 pt (a hand resting on the mouse after the drop) do not count.
    func pointerMoved() {
        guard deliveredTimer != nil, let start = deliveredPointer else { return }
        let p = pointerLocation()
        if hypot(p.x - start.x, p.y - start.y) >= 3 {
            DragLog.event("popover close-after-delivery cancelled by the pointer")
            cancelDeliveredClose()
        }
    }

    func cancelDeliveredClose() {
        deliveredTimer?.invalidate()
        deliveredTimer = nil
        deliveredPointer = nil
    }

    var deliveredClosePending: Bool { deliveredTimer != nil }

    /// Left the icon and the popover for 1.5 s without dropping: close, if the drag opened it (design §6).
    func scheduleDragClose() {
        guard openedByDrag else { return }
        closeTimer?.invalidate()
        closeTimer = Timer.scheduledTimer(withTimeInterval: dragCloseDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.openedByDrag, !self.pointerInPopover, self.model.pending == nil else { return }
                self.close()
            }
        }
    }
}

/// Wires the app together: model, status item, hotkey, notifications, settings window.
@MainActor
public final class AppRuntime: NSObject, NSApplicationDelegate {
    public let options: LaunchOptions
    public internal(set) var model: AppModel!
    var status: StatusItemController?
    var settingsWindow: NSWindow?
    let notifier = Notifier()
    let loginItem: LoginItemControlling = SystemLoginItem()
    var timer: Timer?

    public init(options: LaunchOptions) {
        self.options = options
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        MainMenu.install()
        if let dir = options.screenshotDir {
            Screenshots.run(into: dir, replay: options.replay)
            return
        }
        if options.replay == nil { AppRuntime.migrateFromOldApp(loginItem: loginItem) }
        model = AppRuntime.makeModel(replay: options.replay)
        let actions = PopoverActions(openSettings: { [weak self] in self?.openSettings() },
                                     quit: { NSApp.terminate(nil) },
                                     close: { [weak self] in self?.status?.close() })
        status = StatusItemController(model: model, actions: actions)
        status?.startDragApproach()
        notifier.setUp()
        notifier.onOpenReceived = { [weak self] in
            self?.model.selectTab(.received)
            self?.status?.show(fromDrag: false)
        }
        model.onReceivedFile = { f in
            // the quarantine attribute was set by the receiver before the file got its name; a failure
            // is shown on the entry in "Получени" and logged here
            if let why = f.quarantineError { NSLog("SessionDrop: quarantine not set on %@: %@", f.path, why) }
            self.model.notices.add(f, at: Date())
        }
        model.onNeedMachines = { [weak self] in self?.openSettings() }
        applyHotkey()
        model.start()
        Updater.shared.start() // does nothing while SUPublicEDKey is the placeholder (dev and CI builds)
        // first start: no machine yet, so the settings open on the SSH alias field with the explanation
        if model.settings.machines.isEmpty { openSettings() }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.model.tick()
                for n in self.model.notices.due(at: Date()) { self.notifier.post(n) }
            }
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        status?.show(fromDrag: false)
        return true
    }

    func applyHotkey() {
        let ok = GlobalHotkey.shared.register(model.settings.hotkey) { [weak self] in
            self?.status?.hotkeyPressed()
        }
        model.settings.hotkeyConflict = !ok
    }

    func openSettings() {
        if settingsWindow == nil {
            settingsWindow = AppRuntime.makeSettingsWindow(model: model, loginItem: loginItem,
                                                           onHotkeyChange: { [weak self] in self?.applyHotkey() })
        }
        status?.close()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// The settings window as `openSettings()` shows it (also used by the screenshots).
    static func makeSettingsWindow(model: AppModel, loginItem: LoginItemControlling,
                                   onHotkeyChange: @escaping () -> Void = {}) -> NSWindow {
        let view = SettingsView(model: model, loginItem: loginItem, onHotkeyChange: onHotkeyChange)
        let hc = NSHostingController(rootView: view)
        // A grouped Form scrolls, so it reports no height of its own: with the default sizing the
        // window took the content's 0 pt height and showed only its title bar (520x32, v0.1.0).
        // Only the minimum follows the content; the size is set here.
        // https://developer.apple.com/documentation/swiftui/nshostingcontroller/sizingoptions
        hc.sizingOptions = [.minSize]
        let w = NSWindow(contentViewController: hc)
        w.title = tr("Настройки", "Settings")
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.contentMinSize = SettingsView.minSize
        w.setContentSize(SettingsView.defaultSize)
        return w
    }

    /// Copies settings, usage and history of the old app (once), see `LegacyMigration`.
    static func migrateFromOldApp(loginItem: LoginItemControlling) {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let r = LegacyMigration.run(defaults: .standard,
                                    oldValues: UserDefaults.standard.persistentDomain(forName: LegacyMigration.oldDomain),
                                    oldSupport: base.appendingPathComponent(LegacyMigration.oldSupportName),
                                    newSupport: base.appendingPathComponent(LegacyMigration.supportName),
                                    enableLoginItem: { try loginItem.set(true) })
        if !r.copiedKeys.isEmpty { NSLog("SessionDrop: copied %d settings from the old app", r.copiedKeys.count) }
        if let e = r.loginItemError { NSLog("SessionDrop: could not register the login item: %@", e) }
        if let e = r.supportError { NSLog("SessionDrop: could not copy the old history: %@", e) }
    }

    /// Production wiring, or `--replay` with a private defaults suite and a temp receive folder.
    public static func makeModel(replay: URL?) -> AppModel {
        let defaults: UserDefaults
        let receiveRoot: URL
        let backendFactory: AppModel.BackendFactory
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SessionDrop")
        if let replay {
            let suite = "net.fleetq.sessiondrop.replay"
            UserDefaults.standard.removePersistentDomain(forName: suite)
            defaults = UserDefaults(suiteName: suite)!
            receiveRoot = FileManager.default.temporaryDirectory.appendingPathComponent("sessiondrop-replay-\(UUID().uuidString.prefix(8))")
            try? FileManager.default.createDirectory(at: receiveRoot, withIntermediateDirectories: true)
            let fixture = try? ReplayFixture(contentsOf: replay)
            backendFactory = { name, settings in
                MachineBackends.replay(name: name, fixture: fixture ?? ReplayFixture(calls: [], watch: []),
                                       receiveRoot: receiveRoot, ledgerDir: nil)
            }
        } else {
            defaults = .standard
            receiveRoot = URL(fileURLWithPath: "")
            backendFactory = { name, settings in
                MachineBackends.ssh(name: name, receiveRoot: settings.receiveFolderURL, ledgerDir: support,
                                    bundle: AppRuntime.helperBundle(), quarantine: SystemQuarantine())
            }
        }
        let settings = SettingsModel(defaults: defaults)
        // the recorded stream comes from one machine; its name in the replay is "devbox"
        if replay != nil, settings.machines.isEmpty { try? settings.addMachine("devbox") }
        let usage = DefaultsUsageStore(defaults: defaults)
        let received = ReceivedModel(store: FileReceivedStore(url: support.appendingPathComponent(
            replay == nil ? "received-history.json" : "received-history-replay.json")))
        return AppModel(settings: settings, list: SessionListModel(usage: usage), received: received,
                        clipboard: PasteboardClipboard(), factory: backendFactory)
    }

    /// `Contents/Resources/helpers/sessiondrop-<os>-<arch>` and its version (`VERSION` file written by the
    /// bundle script, else the app's own version).
    public static func helperBundle(resources: URL? = Bundle.main.resourceURL) -> HelperBundle? {
        guard let dir = resources?.appendingPathComponent("helpers"),
              FileManager.default.fileExists(atPath: dir.path) else { return nil }
        let v = (try? String(contentsOf: dir.appendingPathComponent("VERSION"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (v?.isEmpty == false ? v : nil)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
        return HelperBundle(directory: dir, version: version)
    }
}
