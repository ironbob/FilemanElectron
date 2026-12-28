// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FilemanUI",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FilemanUI", targets: ["FilemanUI"]),
    ],
    dependencies: [
        .package(path: "../FilemanCoreFFI"),
        .package(path: "../FilemanHost"),
        .package(url: "https://github.com/mpvkit/MPVKit.git", exact: "1.1.1"),
        .package(url: "https://github.com/CodeEditApp/CodeEditTextView.git", exact: "0.9.1"),
    ],
    targets: [
        .target(
            name: "FilemanUI",
            dependencies: [
                "FilemanCoreFFI",
                "FilemanHost",
                .product(name: "MPVKit", package: "MPVKit"),
                .product(name: "CodeEditTextView", package: "CodeEditTextView"),
            ],
            resources: [.copy("Themes")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
