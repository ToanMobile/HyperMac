// swift-tools-version: 5.9
// SPDX-License-Identifier: GPL-3.0-only
// HyperMac — Copyright (C) 2026 Nguyễn Khắc Đại
// Licensed under the GNU General Public License v3.0 (see LICENSE).
import PackageDescription

let package = Package(
    name: "HyperMac",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "VirtualDisplayBridge",
            path: "Sources/VirtualDisplayBridge",
            publicHeadersPath: "include"
        ),
        .target(
            name: "TelexCore",
            path: "Sources/TelexCore"
        ),
        .executableTarget(
            name: "HyperMac",
            dependencies: ["VirtualDisplayBridge", "TelexCore"],
            path: "Sources",
            exclude: ["VirtualDisplayBridge", "TelexCore"],
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("Vision"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
            ]
        ),
        .testTarget(name: "ScreenshotAnnotationTests", dependencies: ["HyperMac"], path: "Tests/ScreenshotAnnotationTests"),
        .testTarget(name: "PresenceAndTelexTests", dependencies: ["HyperMac", "TelexCore"], path: "Tests/PresenceAndTelexTests")
    ]
)
