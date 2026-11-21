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
        .executable(name: "deskfuse-tcp-mux-poc", targets: ["TCPMuxPoC"]),
        .executable(name: "deskfuse-clipboard-poc", targets: ["ClipboardPoC"]),
    ],
    targets: [
        .target(name: "DeskFuseCore", path: "DeskFuseCore"),
        .executableTarget(name: "InputPoC", dependencies: ["DeskFuseCore"], path: "Tests/InputPoC"),
        .executableTarget(name: "NetworkPoC", dependencies: ["DeskFuseCore"], path: "Tests/NetworkPoC"),
        .executableTarget(name: "QUICChannelsPoC", dependencies: ["DeskFuseCore"], path: "Tests/QUICChannelsPoC"),
        .executableTarget(name: "TCPMuxPoC", dependencies: ["DeskFuseCore"], path: "Tests/TCPMuxPoC"),
        .executableTarget(name: "ClipboardPoC", dependencies: ["DeskFuseCore"], path: "Tests/ClipboardPoC"),
        .testTarget(name: "DeskFuseCoreTests", dependencies: ["DeskFuseCore"], path: "Tests/DeskFuseCoreTests"),
    ],
    swiftLanguageModes: [.v6]
)
