import Foundation

/// One-time move of the owner's settings, usage counts and history from the old app (v0.1.x).
/// Runs at start, before the model is built. The old app's own files stay where they are.
public enum LegacyMigration {
    /// Preferences domain of the old app.
    public static let oldDomain = "com.katsarov.podai" // oss:keep
    /// Folder name of the old app in Application Support.
    public static let oldSupportName = "Podai" // oss:keep
    public static let supportName = "SessionDrop"
    /// Set in the new defaults when the keys were copied (an ISO 8601 timestamp).
    public static let markerKey = "migration.fromPodai" // oss:keep
    /// Set before the first key is copied and removed with the marker: a start that crashed half-way
    /// is finished on the next start instead of being taken for settings of the new app.
    public static let startedKey = "migration.fromPodaiStarted" // oss:keep

    public struct Result: Equatable, Sendable {
        public var copiedKeys: [String] = []
        public var copiedSupportFiles = false
        /// `settings.launchAtLogin` was on in the old app: the new app registers itself as a login item.
        public var launchAtLogin = false
        public var loginItemError: String?
        public var supportError: String?
    }

    static func isOwned(_ key: String) -> Bool { key.hasPrefix("settings.") || key.hasPrefix("usage.") }

    /// - Parameters:
    ///   - defaults: the new app's defaults.
    ///   - oldValues: what the old domain holds (`UserDefaults.standard.persistentDomain(forName: oldDomain)`).
    ///   - oldSupport / newSupport: the two Application Support folders.
    ///   - enableLoginItem: registers the new app as a login item.
    @MainActor @discardableResult
    public static func run(defaults: UserDefaults, oldValues: [String: Any]?, oldSupport: URL, newSupport: URL,
                           fileManager fm: FileManager = .default, now: Date = Date(),
                           enableLoginItem: () throws -> Void) -> Result {
        var result = Result()

        // defaults: only into a defaults store that has nothing of its own yet
        let unfinished = defaults.bool(forKey: startedKey)
        if let old = oldValues, defaults.object(forKey: markerKey) == nil,
           unfinished || !SettingsModel.usedBefore(defaults) {
            let keys = old.keys.filter(isOwned).sorted()
            if !keys.isEmpty {
                defaults.set(true, forKey: startedKey)
                for k in keys { defaults.set(old[k], forKey: k) }
                defaults.set(ISO8601DateFormatter().string(from: now), forKey: markerKey)
                defaults.removeObject(forKey: startedKey)
                result.copiedKeys = keys
                if old["settings.launchAtLogin"] as? Bool == true {
                    result.launchAtLogin = true
                    do { try enableLoginItem() } catch { result.loginItemError = "\(error)" }
                }
            }
        }

        // files: received history and ledgers, copied under a temporary name and then renamed, so a
        // crash never leaves a half-copied folder that would block the next attempt
        let staging = newSupport.deletingLastPathComponent()
            .appendingPathComponent("." + newSupport.lastPathComponent + ".migrating")
        try? fm.removeItem(at: staging)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: oldSupport.path, isDirectory: &isDir), isDir.boolValue,
           !fm.fileExists(atPath: newSupport.path) {
            do {
                try fm.createDirectory(at: newSupport.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: oldSupport, to: staging)
                try fm.moveItem(at: staging, to: newSupport)
                result.copiedSupportFiles = true
            } catch {
                result.supportError = "\(error)"
            }
        }
        return result
    }
}
