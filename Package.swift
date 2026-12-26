// swift-tools-version: 6.0
// AtomicData: SwiftData-compatible SQLite persistence layer for macOS and Windows.

import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "AtomicData",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "AtomicData", targets: ["AtomicData"]),
        .executable(name: "AtomicDataExample", targets: ["AtomicDataExample"]),
        .executable(name: "AtomicDataNotesExample", targets: ["AtomicDataNotesExample"]),
    ],
    dependencies: [
        .package(path: "../AtomicCore"),
        .package(path: "../AtomicUI"),
    ],
    targets: [
        .macro(
            name: "AtomicDataMacros",
            path: "Sources/AtomicDataMacros"
        ),
        // The system SQLite: winsqlite3 on Windows, sqlite3 elsewhere.
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite"),
        .target(
            name: "AtomicData",
            dependencies: [
                "AtomicDataMacros",
                .product(name: "AtomicCore", package: "AtomicCore"),
                .product(name: "AtomicUI", package: "AtomicUI"),
                "CSQLite",
            ],
            path: "Sources/AtomicData",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedLibrary("winsqlite3", .when(platforms: [.windows])),
                .linkedLibrary("sqlite3", .when(platforms: [.linux, .macOS])),
            ]
        ),
        .executableTarget(
            name: "AtomicDataExample",
            dependencies: [
                "AtomicData",
                .product(name: "AtomicUI", package: "AtomicUI"),
            ],
            path: "Sources/AtomicDataExample",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "AtomicDataNotesExample",
            dependencies: [
                "AtomicData",
                .product(name: "AtomicUI", package: "AtomicUI"),
            ],
            path: "Sources/AtomicDataNotesExample",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "AtomicDataBenchmark",
            dependencies: ["AtomicData"],
            path: "Sources/AtomicDataBenchmark",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "AtomicDataScaleDemo",
            dependencies: [
                "AtomicData",
                .product(name: "AtomicUI", package: "AtomicUI"),
            ],
            path: "Sources/AtomicDataScaleDemo",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "AtomicDataTests",
            dependencies: [
                "AtomicData",
                .product(name: "AtomicCore", package: "AtomicCore"),
                .product(name: "AtomicUI", package: "AtomicUI"),
            ],
            path: "Tests/AtomicDataTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
