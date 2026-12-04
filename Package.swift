// swift-tools-version: 6.0
// Visualiser — M0 risk spikes.
// Open this file in Xcode (File > Open… > Package.swift) or build with `swift build`.
// The real app target (signed .app, entitlements) is added in M1 once Xcode is installed.
import PackageDescription
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let link = "ThirdParty/link"

/// Embeds an Info.plist into a command-line binary (privacy usage strings for TCC prompts).
func embeddedPlist(_ relPath: String) -> [LinkerSetting] {
    [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                   "-Xlinker", "__info_plist", "-Xlinker", "\(root)/\(relPath)"])]
}

let spikeSwift: [SwiftSetting] = [.swiftLanguageMode(.v5)]  // throwaway code; strict concurrency is for the engine

let package = Package(
    name: "Visualiser",
    platforms: [.macOS(.v15)],  // Synchronization (Atomic) needs macOS 15; the gig Mac runs macOS 27
    products: [
        .library(name: "VisCore", targets: ["VisCore"]),
        .library(name: "VisAudio", targets: ["VisAudio"]),
        .library(name: "VisSync", targets: ["VisSync"]),
        .library(name: "VisEngine", targets: ["VisEngine"]),
        .executable(name: "Visualiser", targets: ["Visualiser"]),
        .executable(name: "spike-tap", targets: ["spike-tap"]),
        .executable(name: "spike-link", targets: ["spike-link"]),
        .executable(name: "spike-render", targets: ["spike-render"]),
        .executable(name: "spike-midi", targets: ["spike-midi"]),
        .executable(name: "spike-video", targets: ["spike-video"]),
    ],
    targets: [
        // Ableton Link C API (abl_link) — Link is GPLv2+ (or commercial licence from Ableton).
        .target(
            name: "CLink",
            path: "\(link)/extensions/abl_link",
            sources: ["src/abl_link.cpp"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("../../include"),
                .headerSearchPath("../../modules/asio-standalone/asio/include"),
                .define("LINK_PLATFORM_UNIX", to: "1"),
                .define("LINK_PLATFORM_MACOSX", to: "1"),
                .unsafeFlags(["-w"]),  // silence third-party warnings
            ]
        ),
        // MARK: Engine modules (Swift 6, strict concurrency) — see docs/M1-PLAN.md
        .target(name: "VisCore"),
        .target(name: "VisAudio", dependencies: ["VisCore"]),
        .target(name: "VisSync", dependencies: ["VisCore", "CLink"]),
        .target(name: "VisEngine", dependencies: ["VisCore"], resources: [.copy("Shaders"), .copy("Images")]),
        .testTarget(name: "VisCoreTests", dependencies: ["VisCore"]),
        .testTarget(name: "VisAudioTests", dependencies: ["VisAudio", "VisCore"]),
        .testTarget(name: "VisSyncTests", dependencies: ["VisSync", "VisCore"]),
        // End-to-end clock tests: real VisAudio analyzer + beat tracker feeding the VisSync arbiter (live-sync).
        .testTarget(name: "ClockE2ETests", dependencies: ["VisSync", "VisAudio", "VisCore"]),
        .testTarget(name: "VisEngineTests", dependencies: ["VisEngine", "VisCore"]),
        // The app (M1.6). Bundled into Visualiser.app by Scripts/make-app.sh (Info.plist + resources + ad-hoc signing).
        .executableTarget(name: "Visualiser", dependencies: ["VisCore", "VisAudio", "VisSync", "VisEngine"],
                          path: "App", exclude: ["Info.plist", "Visualiser.entitlements", "AppIcon.icns"]),
        .testTarget(name: "AppLogicTests", dependencies: ["Visualiser", "VisCore", "VisEngine"]),

        // MARK: M0 spikes (throwaway)
        .target(name: "SpikeKit", path: "Spikes/SpikeKit", swiftSettings: spikeSwift),

        .executableTarget(name: "spike-tap", dependencies: ["SpikeKit"], path: "Spikes/tap",
                          exclude: ["Info.plist"], swiftSettings: spikeSwift,
                          linkerSettings: embeddedPlist("Spikes/tap/Info.plist")),
        .executableTarget(name: "spike-link", dependencies: ["CLink", "SpikeKit"], path: "Spikes/link",
                          exclude: ["Info.plist"], swiftSettings: spikeSwift,
                          linkerSettings: embeddedPlist("Spikes/link/Info.plist")),
        .executableTarget(name: "spike-render", dependencies: ["SpikeKit"], path: "Spikes/render",
                          swiftSettings: spikeSwift),
        .executableTarget(name: "spike-midi", dependencies: ["SpikeKit"], path: "Spikes/midi",
                          swiftSettings: spikeSwift),
        .executableTarget(name: "spike-video", dependencies: ["SpikeKit"], path: "Spikes/video",
                          swiftSettings: spikeSwift),
    ],
    cxxLanguageStandard: .cxx17
)
