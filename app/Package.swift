// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftDesk",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SwiftDesk", targets: ["SwiftDesk"])
    ],
    targets: [
        .executableTarget(
            name: "SwiftDesk",
            path: "Sources/SwiftDesk",
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SwiftDeskTests",
            dependencies: ["SwiftDesk"],
            path: "Tests/SwiftDeskTests"
        )
    ]
)
