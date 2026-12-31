// swift-tools-version: 6.0
// FarsightVNC — an open-source VNC client for Apple platforms.
// SPDX-License-Identifier: GPL-3.0-or-later
import PackageDescription

let package = Package(
    name: "FarsightVNC",
    platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
    products: [
        .library(name: "FarsightRFB", targets: ["FarsightRFB"]),
        .library(name: "FarsightCore", targets: ["FarsightCore"]),
        .library(name: "FarsightUI", targets: ["FarsightUI"]),
        .executable(name: "FarsightVNC", targets: ["FarsightMac"]),
        .executable(name: "farsight", targets: ["farsight-cli"]),
    ],
    targets: [
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .target(name: "FarsightRFB", dependencies: ["CZlib"]),
        .target(name: "FarsightCore", dependencies: ["FarsightRFB"]),
        .target(name: "FarsightUI", dependencies: ["FarsightCore", "FarsightRFB"]),
        .executableTarget(name: "FarsightMac", dependencies: ["FarsightUI"]),
        .executableTarget(name: "farsight-cli", dependencies: ["FarsightCore", "FarsightRFB"]),
        .testTarget(name: "FarsightRFBTests", dependencies: ["FarsightRFB", "CZlib"]),
        .testTarget(name: "FarsightCoreTests", dependencies: ["FarsightCore"]),
    ]
)
