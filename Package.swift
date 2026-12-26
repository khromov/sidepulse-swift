// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SidePulse",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "sidepulse", targets: ["sidepulse"]),
        .executable(name: "SidePulseApp", targets: ["SidePulseApp"]),
        .executable(name: "sidepulse-streamdeck", targets: ["sidepulse-streamdeck"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.0"),
    ],
    targets: [
        // Foundation/Darwin/IOKit/SQLite3/Synchronization only: every hook runs the CLI, so it must launch fast.
        .target(
            name: "SidePulseCore",
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        // Finds, checks and installs device firmware; apart from Core, which every hook loads.
        .target(name: "SidePulseFirmware", dependencies: ["SidePulseCore"]),
        // All CLI commands live in a library so they can be unit tested.
        .target(name: "SidePulseCLI", dependencies: ["SidePulseCore", "SidePulseFirmware"]),
        .executableTarget(name: "sidepulse", dependencies: ["SidePulseCLI"]),
        // The Stream Deck plugin, a helper in SidePulse.app that Stream Deck starts.
        .target(name: "SidePulseStreamDeck", dependencies: ["SidePulseCore"]),
        .executableTarget(name: "sidepulse-streamdeck", dependencies: ["SidePulseStreamDeck"]),
        .executableTarget(
            name: "SidePulseApp",
            dependencies: [
                "SidePulseCore",
                "SidePulseFirmware",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                // build-app.sh copies Sparkle.framework into SidePulse.app/Contents/Frameworks.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .testTarget(name: "SidePulseCoreTests", dependencies: ["SidePulseCore"]),
        .testTarget(name: "SidePulseCLITests", dependencies: ["SidePulseCLI", "SidePulseCore", "SidePulseFirmware"]),
        .testTarget(name: "SidePulseStreamDeckTests", dependencies: ["SidePulseStreamDeck", "SidePulseCore"]),
    ],
    swiftLanguageModes: [.v5]
)
