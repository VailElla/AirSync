// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AirSync",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "AirSyncCore", targets: ["AirSyncCore"]),
        .executable(name: "route-probe", targets: ["route-probe"]),
        .executable(name: "acoustic-bench", targets: ["acoustic-bench"]),
        .executable(name: "airsync", targets: ["airsync"]),
        .executable(name: "AirSyncMenuBar", targets: ["AirSyncMenuBar"]),
    ],
    targets: [
        .target(name: "AirSyncRouteReader", linkerSettings: [.linkedFramework("AVFoundation")]),
        .target(
            name: "AirSyncCore",
            dependencies: ["AirSyncRouteReader"],
            path: "Sources/AirSyncCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Network"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "route-probe",
            dependencies: ["AirSyncCore"],
            path: "Sources/route-probe"
        ),
        .executableTarget(
            name: "acoustic-bench",
            dependencies: ["AirSyncCore"],
            path: "Sources/acoustic-bench"
        ),
        .executableTarget(
            name: "airsync",
            dependencies: ["AirSyncCore"],
            path: "Sources/airsync"
        ),
        .executableTarget(
            name: "AirSyncMenuBar",
            dependencies: ["AirSyncCore"],
            path: "Sources/AirSyncMenuBar",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(
            name: "AirSyncCoreTests",
            dependencies: ["AirSyncCore"],
            path: "Tests/AirSyncCoreTests"
        ),
    ]
)
