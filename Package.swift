// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bellhop",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "BellhopSupport", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "Bellhop",
            dependencies: ["BellhopSupport"],
            path: "Sources/Bellhop",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "bellhop-hook",
            dependencies: ["BellhopSupport"],
            path: "Sources/BellhopHook",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "BellhopTests",
            dependencies: ["Bellhop", "BellhopSupport"],
            path: "Tests/BellhopTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
