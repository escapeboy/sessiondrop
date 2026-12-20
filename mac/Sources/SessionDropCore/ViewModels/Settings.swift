import Foundation
import Observation

// Settings (design §8, spec §8): machines, drop action, hotkey, folder for received files,
// launch at login, message template. Persisted in UserDefaults, applied at once.

public struct Hotkey: Codable, Equatable, Sendable {
    /// Carbon modifier masks (`cmdKey`, `shiftKey`, `optionKey`, `controlKey`).
    public static let cmd: UInt32 = 0x0100
    public static let shift: UInt32 = 0x0200
    public static let option: UInt32 = 0x0800
    public static let control: UInt32 = 0x1000

    public var keyCode: UInt32
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// ⌃⌥⌘V (kVK_ANSI_V = 9).
    public static let `default` = Hotkey(keyCode: 9, modifiers: control | option | cmd)

    /// "⌃⌥⌘V"
    public var display: String {
        var s = ""
        if modifiers & Hotkey.control != 0 { s += "⌃" }
        if modifiers & Hotkey.option != 0 { s += "⌥" }
        if modifiers & Hotkey.shift != 0 { s += "⇧" }
        if modifiers & Hotkey.cmd != 0 { s += "⌘" }
        return s + (Hotkey.keyNames[keyCode] ?? "#\(keyCode)")
    }

    /// ANSI layout key codes (Carbon `kVK_ANSI_*`).
    static let keyNames: [UInt32: String] = [
        0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L",
        46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X",
        16: "Y", 6: "Z", 29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
        49: "Space", 36: "↩", 48: "⇥", 53: "⎋",
    ]

    /// A global hotkey needs at least one of ⌃⌥⌘.
    public var isValid: Bool { modifiers & (Hotkey.control | Hotkey.option | Hotkey.cmd) != 0 }
}

public enum SettingsError: Error, Equatable, Sendable, CustomStringConvertible {
    case duplicateMachine
    case emptyMachine
    case templateMustStartWithSessionDrop

    public var description: String {
        switch self {
        case .duplicateMachine: return tr("Вече е добавена", "Already added")
        case .emptyMachine: return tr("Въведи SSH псевдоним", "Enter an SSH alias")
        case .templateMustStartWithSessionDrop: return tr("Шаблонът трябва да започва с [SessionDrop]", "The template must start with [SessionDrop]")
        }
    }
}

public enum MessageTemplate {
    /// The default message of the app's language; a template the owner saved is never replaced.
    public static var defaultText: String {
        tr("[SessionDrop] Файлове от собственика:\n{files}\nБележка: {note}", "[SessionDrop] Files from the owner:\n{files}\nNote: {note}")
    }

    /// The template must start with the mark that the `CLAUDE.md` block recognises.
    public static func validate(_ t: String) -> SettingsError? {
        t.hasPrefix("[SessionDrop]") ? nil : .templateMustStartWithSessionDrop
    }
}

@MainActor
@Observable
public final class SettingsModel {
    /// A new install has no machine: the owner adds an SSH alias on first start (open-source prep).
    public static let defaultMachines: [String] = []
    /// v0.1.0–v0.1.2 used this machine without saving it when the list had never been changed. An
    /// update from those versions keeps it (it is saved on the first start of the new version).
    static let legacyDefaultMachines = ["friday"] // oss:keep

    @ObservationIgnored private let defaults: UserDefaults

    public private(set) var machines: [String]
    public var dropAction: DeliverAction { didSet { defaults.set(dropAction.rawValue, forKey: Keys.dropAction) } }
    public private(set) var hotkey: Hotkey?
    public private(set) var receiveFolder: String
    public var launchAtLogin: Bool { didSet { defaults.set(launchAtLogin, forKey: Keys.launchAtLogin) } }
    public private(set) var template: String
    /// Text under the template field while the typed value is rejected.
    public private(set) var templateError: String?
    public var hotkeyConflict = false

    enum Keys {
        static let machines = "settings.machines"
        static let dropAction = "settings.dropAction"
        static let hotkey = "settings.hotkey"
        static let hotkeyCleared = "settings.hotkeyCleared"
        static let receiveFolder = "settings.receiveFolder"
        static let launchAtLogin = "settings.launchAtLogin"
        static let template = "settings.template"
    }

    /// Any saved setting or usage entry means an earlier version ran with these defaults.
    static func usedBefore(_ defaults: UserDefaults) -> Bool {
        defaults.dictionaryRepresentation().keys.contains { $0.hasPrefix("settings.") || $0.hasPrefix("usage.") }
    }

    public static func defaultReceiveFolder() -> String { NSHomeDirectory() + "/Downloads/SessionDrop" }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.stringArray(forKey: Keys.machines) {
            machines = saved
        } else if SettingsModel.usedBefore(defaults) {
            machines = SettingsModel.legacyDefaultMachines
            defaults.set(SettingsModel.legacyDefaultMachines, forKey: Keys.machines)
        } else {
            machines = SettingsModel.defaultMachines
        }
        dropAction = defaults.string(forKey: Keys.dropAction).flatMap(DeliverAction.init(rawValue:)) ?? .paste
        if defaults.bool(forKey: Keys.hotkeyCleared) {
            hotkey = nil
        } else if let d = defaults.data(forKey: Keys.hotkey), let h = try? JSONDecoder().decode(Hotkey.self, from: d) {
            hotkey = h
        } else {
            hotkey = .default
        }
        receiveFolder = defaults.string(forKey: Keys.receiveFolder) ?? SettingsModel.defaultReceiveFolder()
        launchAtLogin = defaults.bool(forKey: Keys.launchAtLogin)
        template = defaults.string(forKey: Keys.template) ?? MessageTemplate.defaultText
    }

    // machines

    /// Empty or repeated aliases are refused with "Вече е добавена" (design §8).
    public func addMachine(_ alias: String) throws {
        let a = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { throw SettingsError.emptyMachine }
        if machines.contains(a) { throw SettingsError.duplicateMachine }
        machines.append(a)
        defaults.set(machines, forKey: Keys.machines)
    }

    public func removeMachine(_ alias: String) {
        machines.removeAll { $0 == alias }
        defaults.set(machines, forKey: Keys.machines)
    }

    // hotkey

    public func setHotkey(_ h: Hotkey?) {
        hotkey = h
        hotkeyConflict = false
        if let h, let d = try? JSONEncoder().encode(h) {
            defaults.set(d, forKey: Keys.hotkey)
            defaults.set(false, forKey: Keys.hotkeyCleared)
        } else {
            defaults.removeObject(forKey: Keys.hotkey)
            defaults.set(true, forKey: Keys.hotkeyCleared)
        }
    }

    // received folder

    public func setReceiveFolder(_ path: String) {
        receiveFolder = path
        defaults.set(path, forKey: Keys.receiveFolder)
    }

    public var receiveFolderURL: URL { URL(fileURLWithPath: (receiveFolder as NSString).expandingTildeInPath) }

    // template

    /// Applies the typed template when it is valid; otherwise keeps the old one and sets the error.
    @discardableResult
    public func setTemplate(_ t: String) -> Bool {
        if let e = MessageTemplate.validate(t) {
            templateError = e.description
            return false
        }
        templateError = nil
        template = t
        defaults.set(t, forKey: Keys.template)
        return true
    }

    /// What goes to `sessiondrop deliver --template`. Always explicit, so the message comes out in the
    /// app's language (the helper on the machine does not know it). The helper recognises the two
    /// default texts and then also carries plain text and the "outside the folder" mark.
    public var helperTemplate: String? { template }

    /// Back to the default of the current language; nothing stays saved.
    public func resetTemplate() {
        templateError = nil
        template = MessageTemplate.defaultText
        defaults.removeObject(forKey: Keys.template)
    }
}
