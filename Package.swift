// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bellhop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Bellhop",
            path: "Sources/Bellhop",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "bellhop-hook",
            path: "Sources/BellhopHook",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "BellhopTests",
            dependencies: ["Bellhop"],
            path: "Tests/BellhopTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
