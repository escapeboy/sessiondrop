// swift-tools-version: 6.0
import PackageDescription

// SessionDropCore (Foundation + Observation only) and sessiondropctl build and test on Linux and macOS.
// SessionDropAppKit (all app code) and SessionDropApp (the executable, main.swift only) exist on macOS only,
// together with their one extra dependency, Sparkle.
// The code lives in a library so that XCTest can import it: `@testable import` of an executable
// target is not something the Linux and macOS toolchains handle the same way.
var targets: [Target] = [
    .target(name: "SessionDropCore"),
    .executableTarget(name: "sessiondropctl", dependencies: ["SessionDropCore"]),
    .testTarget(name: "SessionDropCoreTests", dependencies: ["SessionDropCore"], exclude: ["Fixtures"]),
]
var products: [Product] = [
    .library(name: "SessionDropCore", targets: ["SessionDropCore"]),
    .executable(name: "sessiondropctl", targets: ["sessiondropctl"]),
]

var dependencies: [Package.Dependency] = []

#if os(macOS)
// Sparkle (updater) is a macOS-only dependency: the Linux build of SessionDropCore and sessiondropctl never sees it.
dependencies.append(.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"))
// The AppKit/SwiftUI layer is built in Swift 5 language mode: AppKit objects (NSPasteboard,
// NSItemProvider, NSDraggingInfo) are not Sendable and this code is main-thread UI glue. SessionDropCore
// stays in Swift 6 mode.
let uiSettings: [SwiftSetting] = [.swiftLanguageMode(.v5)]
targets.append(.target(name: "SessionDropAppKit",
                       dependencies: ["SessionDropCore", .product(name: "Sparkle", package: "Sparkle")],
                       swiftSettings: uiSettings))
targets.append(.executableTarget(name: "SessionDropApp", dependencies: ["SessionDropAppKit"], swiftSettings: uiSettings))
targets.append(.testTarget(name: "SessionDropAppTests", dependencies: ["SessionDropAppKit", "SessionDropCore"],
                           swiftSettings: uiSettings))
products.append(.executable(name: "SessionDropApp", targets: ["SessionDropApp"]))
// The XcodeGen project (mac/project.yml) builds the release app from Sources/SessionDropApp and links this library.
products.append(.library(name: "SessionDropAppKit", targets: ["SessionDropAppKit"]))
#endif

let package = Package(
    name: "SessionDrop",
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
