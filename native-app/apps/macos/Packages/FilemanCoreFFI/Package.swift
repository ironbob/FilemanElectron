// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FilemanCoreFFI",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FilemanCoreFFI", targets: ["FilemanCoreFFI"]),
    ],
    targets: [
        .target(
            name: "FilemanCoreFFI",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
