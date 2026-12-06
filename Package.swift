// swift-tools-version:5.10
import PackageDescription

// SyncCast — multi-speaker synchronized audio streaming for macOS.
// Module ownership and contracts are described in CLAUDE.md.
// NOTE: all targets are declared up front so that parallel work never needs to edit this file.

let package = Package(
    name: "SyncCast",
    platforms: [.macOS(.v14)],
    targets: [
        // ---- Libraries -------------------------------------------------------
        .target(name: "SyncCastCore"),
        .target(name: "CaptureKit", dependencies: ["SyncCastCore"]),
        .target(name: "LocalOutputKit", dependencies: ["SyncCastCore"]),
        .target(name: "EffectsKit", dependencies: ["SyncCastCore"]),
        .target(name: "AirPlayKit", dependencies: ["SyncCastCore"]),
        .target(name: "ReceiverKit", dependencies: ["SyncCastCore"]),
        .target(name: "ControlKit", dependencies: ["SyncCastCore"]),

        // ---- Apps ------------------------------------------------------------
        .executableTarget(
            name: "SyncCast",
            dependencies: ["SyncCastCore", "CaptureKit", "LocalOutputKit", "EffectsKit", "AirPlayKit", "ControlKit"]
        ),
        .executableTarget(
            name: "SyncCastSatellite",
            dependencies: ["SyncCastCore", "LocalOutputKit", "ReceiverKit", "ControlKit"]
        ),

        // ---- Headless probes / self-tests (one per module) ---------------------
        .executableTarget(name: "core-selftest", dependencies: ["SyncCastCore"]),
        .executableTarget(name: "capture-probe", dependencies: ["SyncCastCore", "CaptureKit"]),
        .executableTarget(name: "output-probe", dependencies: ["SyncCastCore", "LocalOutputKit", "EffectsKit"]),
        .executableTarget(name: "airplay-probe", dependencies: ["SyncCastCore", "AirPlayKit"]),
        .executableTarget(name: "receiver-probe", dependencies: ["SyncCastCore", "ReceiverKit"]),
        .executableTarget(name: "control-probe", dependencies: ["SyncCastCore", "ControlKit"]),
        // Talks to the installed virtual output device (Drivers/VirtualOutput) through the HAL.
        .executableTarget(name: "driver-probe", dependencies: ["SyncCastCore"]),
        // System test: sender pipeline and receiver(s) together, measuring true end-to-end alignment.
        .executableTarget(
            name: "e2e-probe",
            dependencies: ["SyncCastCore", "CaptureKit", "LocalOutputKit", "EffectsKit", "AirPlayKit", "ReceiverKit"]
        ),
    ],
    swiftLanguageVersions: [.v5]
)
