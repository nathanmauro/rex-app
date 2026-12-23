// swift-tools-version: 6.0

import PackageDescription

// Mirrors `ios/RexApp.xcodeproj/project.pbxproj` compiler settings:
// - `SWIFT_VERSION = 6.0` (strict concurrency enabled by swift-tools-version 6.0 / `.v6` mode)
// - `SWIFT_DEFAULT_ACTOR_ISOLATION` is unset (defaults to `nonisolated`)
// - No upcoming-feature flags enabled on the iOS app target
let sharedSwiftSettings: [SwiftSetting] = []

let package = Package(
    name: "RexCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "RexCore", targets: ["RexCore"]),
        .library(name: "RexCoreUI", targets: ["RexCoreUI"]),
        .library(name: "RexVoice", targets: ["RexVoice"]),
        .library(name: "RexWire", targets: ["RexWire"]),
        .library(name: "RexTerminalKit", targets: ["RexTerminalKit"]),
        .library(name: "RexFixtures", targets: ["RexFixtures"]),
    ],
    dependencies: [
        .package(url: "https://github.com/livekit/client-sdk-swift", exact: "2.20.1")
    ],
    targets: [
        .target(
            name: "RexFixtures",
            resources: [
                .copy("Fixtures")
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "RexCore",
            dependencies: [
                "RexFixtures"
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "RexCoreUI",
            dependencies: [
                "RexCore"
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "RexVoice",
            dependencies: [
                "RexCore",
                .product(name: "LiveKit", package: "client-sdk-swift"),
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "RexWire",
            dependencies: [
                "RexCore",
                "RexTerminalKit",
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "RexTerminalKit",
            dependencies: [
                "RexCore",
                "RexCoreUI",
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "RexCoreTests",
            dependencies: [
                "RexCore",
                "RexCoreUI",
                "RexVoice",
                "RexWire",
                "RexTerminalKit",
                "RexFixtures",
            ],
            swiftSettings: sharedSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
