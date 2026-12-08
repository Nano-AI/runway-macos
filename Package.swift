// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Runway",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "AgentStatusCore",
            targets: ["AgentStatusCore"]
        ),
        .executable(
            name: "Runway",
            targets: ["AgentStatusApp"]
        )
    ],
    targets: [
        .target(
            name: "AgentStatusCore",
            path: "Sources/AgentStatusCore"
        ),
        .executableTarget(
            name: "AgentStatusApp",
            dependencies: ["AgentStatusCore"],
            path: "Sources/AgentStatusApp",
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "AgentStatusCoreTests",
            dependencies: ["AgentStatusCore"],
            path: "Tests/AgentStatusCoreTests"
        )
    ]
)
