import Foundation

/// The language of every string the owner sees. It follows the macOS UI language (the first of
/// `Locale.preferredLanguages`); English unless that is Bulgarian. `SESSIONDROP_LANG=en|bg` overrides it.
/// Strings are written inline as `tr(bg, en)` pairs so interpolated text stays plain Swift.
public enum UILanguage: Sendable, Equatable {
    case en, bg

    /// Read once at first use; tests set it directly.
    public nonisolated(unsafe) static var current: UILanguage = detect()

    /// `env` is `SESSIONDROP_LANG` (`en`/`bg`) when set, `preferred` is `Locale.preferredLanguages`.
    public static func detect(env: String? = ProcessInfo.processInfo.environment["SESSIONDROP_LANG"],
                              preferred: [String] = Locale.preferredLanguages) -> UILanguage {
        switch env?.lowercased() {
        case "en": return .en
        case "bg": return .bg
        default: break
        }
        return preferred.first?.lowercased().hasPrefix("bg") == true ? .bg : .en
    }
}

/// The Bulgarian or the English text, by `UILanguage.current`.
public func tr(_ bg: String, _ en: String) -> String {
    UILanguage.current == .bg ? bg : en
}
