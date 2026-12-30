// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CorePilot",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CorePilot", targets: ["CorePilot"]),
        .executable(name: "CorePilotHelper", targets: ["CorePilotHelper"]),
        .executable(name: "CorePilotSelfTests", targets: ["CorePilotSelfTests"])
    ],
    targets: [
        .target(
            name: "CorePilotShared",
            path: "Sources/CorePilotShared",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "CorePilot",
            dependencies: ["CorePilotShared"],
            path: "Sources/CorePilot",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "CorePilotHelper",
            dependencies: ["CorePilotShared"],
            path: "Sources/CorePilotHelper",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "CorePilotSelfTests",
            dependencies: ["CorePilotShared"],
            path: "Sources/CorePilotSelfTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "CorePilotTests",
            dependencies: ["CorePilotShared", "CorePilot"],
            path: "Tests/CorePilotTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
