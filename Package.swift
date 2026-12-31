// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MBot2Bridge",
    platforms: [.macOS(.v12), .iOS(.v16)],
    products: [.library(name: "BridgeCore", targets: ["BridgeCore"])],
    targets: [
        .target(name: "BridgeCore"),
        .testTarget(name: "BridgeCoreTests", dependencies: ["BridgeCore"])
    ]
)
