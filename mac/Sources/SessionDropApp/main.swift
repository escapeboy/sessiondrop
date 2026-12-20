import AppKit
import SessionDropAppKit

// SessionDrop.app: menu-bar app without a Dock icon (LSUIElement in Info.plist, accessory policy here
// for runs outside a bundle). Flags: --replay <jsonl>, --screenshot-states <dir>.
let options = LaunchOptions.parse(CommandLine.arguments)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let runtime = MainActor.assumeIsolated { AppRuntime(options: options) }
app.delegate = runtime
app.run()
