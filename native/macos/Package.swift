// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeskFuseNative",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DeskFuseCore", targets: ["DeskFuseCore"]),
        .executable(name: "deskfuse-input-poc", targets: ["InputPoC"]),
        .executable(name: "deskfuse-network-poc", targets: ["NetworkPoC"]),
        .executable(name: "deskfuse-quic-channels-poc", targets: ["QUICChannelsPoC"]),
    ],
    targets: [
        .target(name: "DeskFuseCore", path: "DeskFuseCore"),
        .executableTarget(name: "InputPoC", dependencies: ["DeskFuseCore"], path: "Tests/InputPoC"),
        .executableTarget(name: "NetworkPoC", dependencies: ["DeskFuseCore"], path: "Tests/NetworkPoC"),
        .executableTarget(name: "QUICChannelsPoC", dependencies: ["DeskFuseCore"], path: "Tests/QUICChannelsPoC"),
        .testTarget(name: "DeskFuseCoreTests", dependencies: ["DeskFuseCore"], path: "Tests/DeskFuseCoreTests"),
    ],
    swiftLanguageModes: [.v6]
)
