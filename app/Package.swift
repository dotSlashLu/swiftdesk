// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ScreenSwoop",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: [
        // Direct distribution (Client + Full Host, Developer ID + Notarization)
        .executable(name: "ScreenSwoop", targets: ["ScreenSwoopDirect"]),
        // Mac App Store distribution (Client + Basic Host + Public Host Integration, App Sandbox)
        // Compile-time isolated from SwiftDeskHostFull.
        .executable(name: "ScreenSwoopStore", targets: ["ScreenSwoopStore"]),
        // Standalone macOS Full Host menu bar app (Developer ID + Notarization)
        // Compile-time isolated from SwiftDeskClient.
        .executable(name: "ScreenSwoopHost", targets: ["ScreenSwoopHost"]),
        // Shared libraries (also reusable by XcodeGen Store/Direct/Host targets)
        .library(name: "ScreenSwoopCommon", targets: ["ScreenSwoopCommon"]),
        .library(name: "SwiftDesk", targets: ["SwiftDesk"])
    ],
    dependencies: [
        .package(path: "../Packages/SwiftDeskKit")
    ],
    targets: [
        // Shared localization, styling, distribution profile, host service controller, and resources.
        // Zero dependency on SwiftDeskClient or SwiftDeskHostFull.
        .target(
            name: "ScreenSwoopCommon",
            dependencies: [
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostIntegration", package: "SwiftDeskKit")
            ],
            path: "Sources/ScreenSwoopCommon",
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Shared Client + Host UI library (used by Direct and Store).
        // Zero dependency on SwiftDeskHostFull!
        .target(
            name: "SwiftDesk",
            dependencies: [
                "ScreenSwoopCommon",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskClient", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostIntegration", package: "SwiftDeskKit")
            ],
            path: "Sources/SwiftDesk",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Direct executable: Client + Full Host + WindowMover
        .executableTarget(
            name: "ScreenSwoopDirect",
            dependencies: [
                "ScreenSwoopCommon",
                "SwiftDesk",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostFull", package: "SwiftDeskKit")
            ],
            path: "Sources/ScreenSwoopDirect",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Store executable: Client + Basic Host ONLY (compile-time isolated from SwiftDeskHostFull)
        .executableTarget(
            name: "ScreenSwoopStore",
            dependencies: [
                "ScreenSwoopCommon",
                "SwiftDesk",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostBasic", package: "SwiftDeskKit")
            ],
            path: "Sources/ScreenSwoopStore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Standalone Host executable: Host UI + Full Host ONLY (no Client)
        .executableTarget(
            name: "ScreenSwoopHost",
            dependencies: [
                "ScreenSwoopCommon",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostFull", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostIntegration", package: "SwiftDeskKit")
            ],
            path: "Sources/ScreenSwoopHost",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SwiftDeskTests",
            dependencies: [
                "ScreenSwoopCommon",
                "SwiftDesk",
                .product(name: "SwiftDeskCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskClient", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostCore", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostBasic", package: "SwiftDeskKit"),
                .product(name: "SwiftDeskHostIntegration", package: "SwiftDeskKit")
            ],
            path: "Tests/SwiftDeskTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
