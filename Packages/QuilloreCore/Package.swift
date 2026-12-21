// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "QuilloreCore",
    platforms: [
        .macOS(.v26),
        .iOS(.v18),
    ],
    products: [
        .library(name: "QuilloreCore", targets: ["QuilloreCore"]),
        .executable(name: "quillore", targets: ["QuilloreCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", from: "1.4.0"),
    ],
    targets: [
        .target(
            name: "QuilloreCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Transformers", package: "swift-transformers", condition: .when(platforms: [.macOS])),
            ],
            path: "Sources/QuilloreCore"
        ),
        .executableTarget(
            name: "QuilloreCLI",
            dependencies: [
                "QuilloreCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources/QuilloreCLI",
            exclude: ["Info.plist"]
        ),
        .testTarget(
            name: "QuilloreCoreTests",
            dependencies: ["QuilloreCore"],
            path: "Tests/QuilloreCoreTests"
        ),
    ],
    swiftLanguageModes: [.v6]
)
