// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "TsubasaXApple",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "TsubasaXShared",
            targets: ["TsubasaXShared"]
        ),
        .library(
            name: "TsubasaXDesignSystem",
            targets: ["TsubasaXDesignSystem"]
        ),
        .library(
            name: "TsubasaXCoreBridge",
            targets: ["TsubasaXCoreBridge"]
        ),
        .library(
            name: "TsubasaXDesktopCore",
            targets: ["TsubasaXDesktopCore"]
        ),
    ],
    targets: [
        .target(
            name: "TsubasaXShared",
            path: "Sources/TsubasaXShared"
        ),
        .target(
            name: "TsubasaXDesignSystem",
            dependencies: ["TsubasaXShared"],
            path: "Sources/TsubasaXDesignSystem"
        ),
        .target(
            name: "TsubasaXCoreBridge",
            dependencies: ["TsubasaXShared"],
            path: "Sources/TsubasaXCoreBridge"
        ),
        .target(
            name: "TsubasaXDesktopCore",
            dependencies: [
                "TsubasaXShared",
                "TsubasaXCoreBridge",
            ],
            path: "Sources/TsubasaXDesktopCore"
        ),
        .testTarget(
            name: "TsubasaXSharedTests",
            dependencies: [
                "TsubasaXShared",
                "TsubasaXCoreBridge",
                "TsubasaXDesktopCore",
            ],
            path: "Tests/TsubasaXSharedTests"
        ),
    ]
)
