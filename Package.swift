// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DroidAlly",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "DroidAlly", targets: ["DroidAlly"]),
        .executable(name: "DroidAllySupervisor", targets: ["DroidAllySupervisor"]),
        .executable(name: "DroidAllyAvailability", targets: ["DroidAllyAvailability"]),
        .executable(name: "DroidAllyCompanionBroker", targets: ["DroidAllyCompanionBroker"]),
    ],
    targets: [
        .executableTarget(name: "DroidAllySupervisor"),
        .target(name: "DroidAllyCore"),
        .target(name: "AnonymousUsage"),
        .executableTarget(name: "DroidAllyAvailability", dependencies: ["DroidAllyCore"]),
        .executableTarget(name: "DroidAllyCompanionBroker", dependencies: ["DroidAllyCore"]),
        .target(name: "DroidAllyStreaming", dependencies: ["DroidAllyCore"]),
        .executableTarget(name: "DroidAlly", dependencies: ["DroidAllyCore", "DroidAllyStreaming", "AnonymousUsage"]),
        .testTarget(name: "AnonymousUsageTests", dependencies: ["AnonymousUsage"]),
        .testTarget(name: "DroidAllyCoreTests", dependencies: ["DroidAllyCore", "DroidAllyStreaming"]),
    ]
)
