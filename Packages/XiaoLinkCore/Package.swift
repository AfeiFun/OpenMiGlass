// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XiaoLinkCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "XiaoLinkCore",
            targets: ["XiaoLinkCore"]
        ),
    ],
    targets: [
        .target(
            name: "XiaoLinkCore",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
        .testTarget(
            name: "XiaoLinkCoreTests",
            dependencies: ["XiaoLinkCore"],
            resources: [
                .copy("Resources"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
