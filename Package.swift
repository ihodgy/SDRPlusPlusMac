// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SDRPlusPlusMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SDRPlusPlusCore", targets: ["SDRPlusPlusCore"]),
        .executable(name: "SDRPlusPlus", targets: ["SDRPlusPlusApp"])
    ],
    targets: [
        .target(
            name: "CMBELib",
            path: "Sources/CMBELib",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .unsafeFlags(["-Wno-unused-variable", "-Wno-unused-but-set-variable", "-Wno-deprecated-declarations"])
            ]
        ),
        .target(
            name: "SDRPlusPlusCore",
            dependencies: ["CMBELib"],
            resources: [
                .copy("Resources/colormaps"),
                .copy("Resources/bandplans"),
                .copy("Resources/themes"),
                .copy("Resources/icons")
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Network")
            ]
        ),
        .executableTarget(
            name: "SDRPlusPlusApp",
            dependencies: ["SDRPlusPlusCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation")
            ]
        ),
        .testTarget(
            name: "SDRPlusPlusCoreTests",
            dependencies: ["SDRPlusPlusCore"]
        )
    ]
)
