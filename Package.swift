// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bellhop",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Exactly 2.10.1: a binary target whose checksum is in Sparkle's manifest, so every machine gets the same bytes.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(name: "BellhopSupport", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "Bellhop",
            dependencies: [
                "BellhopSupport",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/Bellhop",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                // The app bundle keeps Sparkle in Contents/Frameworks (scripts/assemble-app.sh).
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        ),
        .executableTarget(
            name: "bellhop-hook",
            dependencies: ["BellhopSupport"],
            path: "Sources/BellhopHook",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Linked into the tests only: it ends a test process that has outlived `swift test`.
        .target(name: "TestOrphanGuard", path: "Tests/TestOrphanGuard"),
        .testTarget(
            name: "BellhopTests",
            dependencies: ["Bellhop", "BellhopSupport", "TestOrphanGuard"],
            path: "Tests/BellhopTests",
            resources: [.copy("Fixtures/external-v1")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
