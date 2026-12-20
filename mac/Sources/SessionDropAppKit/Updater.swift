import AppKit
import Combine
import Foundation
import Sparkle

/// Sparkle 2 updater. Reads SUFeedURL, SUPublicEDKey and SUEnableAutomaticChecks from Info.plist.
/// While the bundle carries the placeholder key (dev and CI builds, `swift run`) the updater is never
/// started: Sparkle would refuse to run and show an error at launch.
/// https://sparkle-project.org/documentation/programmatic-setup/
public final class Updater: NSObject, ObservableObject, NSMenuItemValidation {
    public static let placeholderKey = "REPLACE_WITH_SESSIONDROP_ED_PUBLIC_KEY"
    /// One Sparkle controller per app.
    public static let shared = Updater()

    private let controller: SPUStandardUpdaterController
    public let isConfigured: Bool
    private var started = false
    @Published public private(set) var canCheckForUpdates = false

    private override init() {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        isConfigured = !key.isEmpty && key != Updater.placeholderKey && !key.hasPrefix("$(")
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        super.init()
    }

    /// Starts the scheduled checks. Call once at launch; does nothing in a build without a real key.
    public func start() {
        guard isConfigured, !started else { return }
        started = true
        controller.startUpdater()
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
    }

    /// Target of the "Check for Updates…" menu item.
    @objc public func checkForUpdates(_ sender: Any?) {
        guard isConfigured, started else { return }
        controller.checkForUpdates(sender)
    }

    /// "Automatically check for updates" in the settings window.
    public var automaticallyChecksForUpdates: Bool {
        get { isConfigured && controller.updater.automaticallyChecksForUpdates }
        set {
            guard isConfigured else { return }
            objectWillChange.send()
            controller.updater.automaticallyChecksForUpdates = newValue
        }
    }

    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        isConfigured && started && canCheckForUpdates
    }
}
