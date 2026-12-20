// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "QuilloreMobile",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "QuilloreMobile", targets: ["QuilloreMobile"]),
    ],
    targets: [
        .systemLibrary(
            name: "CQuilloreMobile",
            path: "Sources/CQuilloreMobile"
        ),
        .target(
            name: "QuilloreMobile",
            dependencies: ["CQuilloreMobile"],
            path: "Sources/QuilloreMobile"
        ),
    ]
)
