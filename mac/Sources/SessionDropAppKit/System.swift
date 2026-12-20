import AppKit
import Carbon.HIToolbox
import Darwin
import SessionDropCore
import ServiceManagement
import UserNotifications

// Quarantine, login item, global hotkey, notifications.

/// `com.apple.quarantine` on every received file (spec §9, design §7): the value is
/// `flags;hex-time;agent;uuid`, as written by downloading apps. The app never opens or runs a file.
/// https://developer.apple.com/library/archive/releasenotes/Carbon/RN-LaunchServices/
public enum Quarantine {
    public static let attribute = "com.apple.quarantine"

    public static func apply(to url: URL, now: Date = Date()) throws {
        let value = "0081;\(String(Int(now.timeIntervalSince1970), radix: 16));SessionDrop;\(UUID().uuidString)"
        let rc = value.withCString { setxattr(url.path, attribute, $0, strlen($0), 0, 0) }
        if rc != 0 { throw SessionDropError.local("quarantine \(url.path): errno \(errno)") }
    }

    public static func read(_ url: URL) -> String? {
        let n = getxattr(url.path, attribute, nil, 0, 0, 0)
        guard n > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        let got = getxattr(url.path, attribute, &buf, n, 0, 0)
        guard got > 0 else { return nil }
        return String(decoding: buf.prefix(got), as: UTF8.self)
    }
}

/// What the receiver calls on the partial file, before it is linked into the receive folder.
public struct SystemQuarantine: QuarantineApplying {
    public init() {}
    public func apply(to url: URL) throws { try Quarantine.apply(to: url) }
}

/// "Пускане при вход": SMAppService.mainApp (macOS 13+).
/// https://developer.apple.com/documentation/servicemanagement/smappservice
public protocol LoginItemControlling {
    var isEnabled: Bool { get }
    func set(_ on: Bool) throws
}

public struct SystemLoginItem: LoginItemControlling {
    public init() {}
    public var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    public func set(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}

/// Global hotkey with Carbon `RegisterEventHotKey`: no Accessibility permission needed.
/// https://developer.apple.com/documentation/carbon/1460114-registereventhotkey
@MainActor
public final class GlobalHotkey {
    public static let shared = GlobalHotkey()
    private var ref: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    var action: (() -> Void)?

    /// Returns false when the combination is taken (`eventHotKeyExistsErr`) or cannot be registered.
    @discardableResult
    public func register(_ hk: Hotkey?, action: @escaping () -> Void) -> Bool {
        unregister()
        guard let hk, hk.isValid else { return true }
        self.action = action
        if handlerRef == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { GlobalHotkey.shared.action?() } }
                return noErr
            }, 1, &spec, nil, &handlerRef)
        }
        let id = EventHotKeyID(signature: OSType(0x504F_4441), id: 1) // 'PODA'
        let st = RegisterEventHotKey(hk.keyCode, hk.modifiers, id, GetApplicationEventTarget(), 0, &ref)
        if st != noErr { ref = nil }
        return st == noErr
    }

    public func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }
}

/// Notifications for received files (design §7): "Покажи във Finder" action, click opens "Получени".
/// https://developer.apple.com/documentation/usernotifications
@MainActor
public final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    public static let showInFinder = "sessiondrop.showInFinder"
    static let category = "sessiondrop.received"

    public var onOpenReceived: (() -> Void)?
    private var enabled: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app") }

    public override init() { super.init() }

    /// Asks for permission on first start; a refusal leaves only the list.
    public func setUp() {
        guard enabled else { return }
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        let a = UNNotificationAction(identifier: Notifier.showInFinder, title: tr("Покажи във Finder", "Show in Finder"), options: [])
        c.setNotificationCategories([UNNotificationCategory(identifier: Notifier.category, actions: [a],
                                                            intentIdentifiers: [], options: [])])
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public func post(_ n: ReceivedNotice) {
        guard enabled else { return }
        let c = UNMutableNotificationContent()
        c.title = n.title
        c.body = n.body
        c.categoryIdentifier = Notifier.category
        c.userInfo = ["files": n.files]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    public static func reveal(_ files: [String]) {
        let urls = files.map { URL(fileURLWithPath: $0) }
        if urls.count == 1 {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        } else if let first = urls.first {
            NSWorkspace.shared.open(first.deletingLastPathComponent())
        }
    }

    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   didReceive response: UNNotificationResponse) async {
        let files = response.notification.request.content.userInfo["files"] as? [String] ?? []
        let action = response.actionIdentifier
        await MainActor.run {
            if action == Notifier.showInFinder { Notifier.reveal(files) } else { self.onOpenReceived?() }
        }
    }

    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions { [.banner, .sound] }
}
