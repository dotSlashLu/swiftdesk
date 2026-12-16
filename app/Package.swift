// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ScreenSwoop",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "ScreenSwoop", targets: ["SwiftDesk"])
    ],
    dependencies: [
        .package(path: "../Packages/SwiftDeskKit")
    ],
    targets: [
        .executableTarget(
            name: "SwiftDesk",
            dependencies: [
                .product(name: "SwiftDeskKit", package: "SwiftDeskKit")
            ],
            path: "Sources/SwiftDesk",
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SwiftDeskTests",
            dependencies: [
                "SwiftDesk",
                .product(name: "SwiftDeskKit", package: "SwiftDeskKit")
            ],
            path: "Tests/SwiftDeskTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
