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
        .testTarget(
            name: "OroSharedTests",
            dependencies: [
                "OroShared",
                "OroCoreBridge",
            ],
            path: "Tests/OroSharedTests"
        ),
    ]
)
