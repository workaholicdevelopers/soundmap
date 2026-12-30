// swift-tools-version: 6.0
// SoundmapCore — the engine, models and services of Soundmap (no UI).
// SoundmapProtocol — the Mac <-> iPhone remote protocol (SPEC section 2), shared with the iOS app.
import PackageDescription

let package = Package(
    name: "SoundmapCore",
    platforms: [.macOS("14.2"), .iOS(.v17)],
    products: [
        .library(name: "SoundmapProtocol", targets: ["SoundmapProtocol"]),
        .library(name: "SoundmapCore", targets: ["SoundmapCore"]),
    ],
    targets: [
        .target(
            name: "SoundmapProtocol",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "SoundmapCore",
            dependencies: ["SoundmapProtocol"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Network"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Vision"),
                .linkedFramework("CoreMotion"),
            ]
        ),
    ]
)
