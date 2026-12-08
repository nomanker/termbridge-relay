// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HerdrCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "HerdrCore", targets: ["HerdrCore"]),
    ],
    targets: [
        .target(
            name: "HerdrCore",
            path: "Sources/HerdrCore"
        ),
        .testTarget(
            name: "HerdrCoreTests",
            dependencies: ["HerdrCore"],
            path: "Tests/HerdrCoreTests"
        ),
    ]
)
