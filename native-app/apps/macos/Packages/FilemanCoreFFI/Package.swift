// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FilemanCoreFFI",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FilemanCoreFFI", targets: ["FilemanCoreFFI"]),
    ],
    targets: [
        .binaryTarget(name: "fm_ffiFFI", path: "Generated/FilemanCoreFFI.xcframework"),
        .target(
            name: "FilemanRust",
            dependencies: ["fm_ffiFFI"],
            path: "Generated/Swift",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("iconv"), .linkedLibrary("sqlite3"), .linkedFramework("CoreServices"),
                             .linkedFramework("Security"), .linkedFramework("SystemConfiguration")]
        ),
        .target(
            name: "FilemanCoreFFI",
            dependencies: ["FilemanRust"],
            resources: [.copy("Samples")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(name: "FilemanCoreFFITests", dependencies: ["FilemanCoreFFI"]),
    ]
)
