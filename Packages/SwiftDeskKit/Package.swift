// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftDeskKit",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "SwiftDeskKit",
            targets: ["SwiftDeskKit"]
        )
    ],
    targets: [
        .target(
            name: "SwiftDeskKit",
            path: "Sources/SwiftDeskKit",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "SwiftDeskKitTests",
            dependencies: ["SwiftDeskKit"],
            path: "Tests/SwiftDeskKitTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
