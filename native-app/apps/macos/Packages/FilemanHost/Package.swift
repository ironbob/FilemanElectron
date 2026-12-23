// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FilemanHost",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FilemanHost", targets: ["FilemanHost"]),
    ],
    dependencies: [
        .package(path: "../FilemanCoreFFI"),
    ],
    targets: [
        .target(
            name: "FilemanHost",
            dependencies: ["FilemanCoreFFI"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
