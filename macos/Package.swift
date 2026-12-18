// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "TermBridgeHerdrApp",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "TermBridgeHerdrApp", targets: ["TermBridgeHerdrApp"]),
        .executable(name: "VncJpegEncoder", targets: ["VncJpegEncoder"]),
        .executable(name: "DesktopStreamHelper", targets: ["DesktopStreamHelper"]),
        .executable(name: "TetherSshProxy", targets: ["TetherSshProxy"]),
    ],
    targets: [
        .executableTarget(
            name: "TermBridgeHerdrApp",
            path: "Sources/TermBridgeHerdrApp"
        ),
        .executableTarget(
            name: "VncJpegEncoder",
            path: "Sources/VncJpegEncoder"
        ),
        .executableTarget(
            name: "DesktopStreamHelper",
            path: "Sources/DesktopStreamHelper"
        ),
        .executableTarget(
            name: "TetherSshProxy",
            path: "Sources/TetherSshProxy"
        ),
    ]
)
