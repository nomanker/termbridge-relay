// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "TermBridgeHerdrApp",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "TermBridgeHerdrApp", targets: ["TermBridgeHerdrApp"]),
    ],
    targets: [
        .executableTarget(
            name: "TermBridgeHerdrApp",
            path: "Sources/TermBridgeHerdrApp"
        ),
    ]
)
