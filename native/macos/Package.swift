// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DeskFuseNative",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DeskFuseCore", targets: ["DeskFuseCore"]),
        .executable(name: "DeskFuseNativeApp", targets: ["DeskFuseApp"]),
        .executable(name: "DeskFuseOCRWorker", targets: ["DeskFuseOCRWorker"]),
        .executable(name: "deskfuse-input-poc", targets: ["InputPoC"]),
        .executable(name: "deskfuse-input-platform-poc", targets: ["InputPlatformPoC"]),
        .executable(name: "deskfuse-network-poc", targets: ["NetworkPoC"]),
        .executable(name: "deskfuse-quic-channels-poc", targets: ["QUICChannelsPoC"]),
        .executable(name: "deskfuse-tcp-mux-poc", targets: ["TCPMuxPoC"]),
        .executable(name: "deskfuse-control-poc", targets: ["ControlPoC"]),
        .executable(name: "deskfuse-pairing-poc", targets: ["PairingPoC"]),
        .executable(name: "deskfuse-clipboard-poc", targets: ["ClipboardPoC"]),
        .executable(name: "deskfuse-history-poc", targets: ["HistoryPoC"]),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "CSQLite", pkgConfig: "sqlite3"),
        .target(name: "DeskFuseCore", dependencies: ["CSQLite"], path: "DeskFuseCore"),
        .target(name: "DeskFuseAppSupport", dependencies: ["DeskFuseCore"], path: "DeskFuseAppSupport"),
        .target(name: "DeskFuseOCR", dependencies: ["DeskFuseCore"], path: "DeskFuseOCR"),
        .executableTarget(name: "DeskFuseOCRWorker", dependencies: ["DeskFuseCore", "DeskFuseOCR"], path: "DeskFuseOCRWorker"),
        .executableTarget(name: "DeskFuseApp", dependencies: ["DeskFuseCore", "DeskFuseAppSupport"], path: "DeskFuseApp", exclude: ["DESIGN.md", "DEVICES_DESIGN.md"]),
        .executableTarget(name: "InputPoC", dependencies: ["DeskFuseCore"], path: "Tests/InputPoC"),
        .executableTarget(name: "InputPlatformPoC", dependencies: ["DeskFuseCore"], path: "Tests/InputPlatformPoC"),
        .executableTarget(name: "NetworkPoC", dependencies: ["DeskFuseCore"], path: "Tests/NetworkPoC"),
        .executableTarget(name: "QUICChannelsPoC", dependencies: ["DeskFuseCore"], path: "Tests/QUICChannelsPoC"),
        .executableTarget(name: "TCPMuxPoC", dependencies: ["DeskFuseCore"], path: "Tests/TCPMuxPoC"),
        .executableTarget(name: "ControlPoC", dependencies: ["DeskFuseCore"], path: "Tests/ControlPoC"),
        .executableTarget(name: "PairingPoC", dependencies: ["DeskFuseCore"], path: "Tests/PairingPoC"),
        .executableTarget(name: "ClipboardPoC", dependencies: ["DeskFuseCore"], path: "Tests/ClipboardPoC"),
        .executableTarget(name: "HistoryPoC", dependencies: ["DeskFuseCore"], path: "Tests/HistoryPoC"),
        .testTarget(name: "DeskFuseCoreTests", dependencies: ["DeskFuseCore"], path: "Tests/DeskFuseCoreTests"),
        .testTarget(name: "DeskFuseAppSupportTests", dependencies: ["DeskFuseCore", "DeskFuseAppSupport", "DeskFuseOCR", "DeskFuseOCRWorker"], path: "Tests/DeskFuseAppSupportTests"),
    ],
    swiftLanguageModes: [.v6]
)
