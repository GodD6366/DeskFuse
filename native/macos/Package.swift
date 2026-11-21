// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeskFuseNative",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DeskFuseCore", targets: ["DeskFuseCore"]),
        .executable(name: "deskfuse-input-poc", targets: ["InputPoC"]),
    ],
    targets: [
        .target(name: "DeskFuseCore", path: "DeskFuseCore"),
        .executableTarget(name: "InputPoC", dependencies: ["DeskFuseCore"], path: "Tests/InputPoC"),
        .testTarget(name: "DeskFuseCoreTests", dependencies: ["DeskFuseCore"], path: "Tests/DeskFuseCoreTests"),
    ],
    swiftLanguageModes: [.v6]
)
