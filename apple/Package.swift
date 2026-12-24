// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "OroApple",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "OroShared",
            targets: ["OroShared"]
        ),
        .library(
            name: "OroDesignSystem",
            targets: ["OroDesignSystem"]
        ),
        .library(
            name: "OroCoreBridge",
            targets: ["OroCoreBridge"]
        ),
        .library(
            name: "OroDesktopCore",
            targets: ["OroDesktopCore"]
        ),
    ],
    targets: [
        .target(
            name: "OroShared",
            path: "Sources/OroShared"
        ),
        .target(
            name: "OroDesignSystem",
            dependencies: ["OroShared"],
            path: "Sources/OroDesignSystem"
        ),
        .target(
            name: "OroCoreBridge",
            dependencies: ["OroShared"],
            path: "Sources/OroCoreBridge"
        ),
        .target(
            name: "OroDesktopCore",
            dependencies: ["OroShared"],
            path: "Sources/OroDesktopCore"
        ),
        .testTarget(
            name: "OroSharedTests",
            dependencies: [
                "OroShared",
                "OroCoreBridge",
                "OroDesktopCore",
            ],
            path: "Tests/OroSharedTests"
        ),
    ]
)
