// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "DeskFuseNative",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DeskFuseCore", targets: ["DeskFuseCore"]),
        .executable(name: "DeskFuseNativeApp", targets: ["DeskFuseApp"]),
        .executable(name: "DeskFuseOCRWorker", targets: ["DeskFuseOCRWorker"]),
        .executable(name: "DeskFuseClipboardWorker", targets: ["DeskFuseClipboardWorker"]),
        .executable(name: "deskfuse-windows-interop", targets: ["WindowsInteropHarness"]),
        .executable(name: "deskfuse-remote-desktop-poc", targets: ["RemoteDesktopPoC"]),
        .executable(name: "deskfuse-migration", targets: ["DeskFuseMigrationTool"]),
        .executable(name: "DeskFuseHIDRecoveryHelper", targets: ["DeskFuseHIDRecoveryHelper"]),
        .executable(name: "DeskFuseUpdateHelper", targets: ["DeskFuseUpdateHelper"]),
        .executable(name: "deskfuse", targets: ["DeskFuseCLI"]),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "CSQLite", pkgConfig: "sqlite3"),
        .target(
            name: "COpus",
            path: "COpus",
            publicHeadersPath: "include",
            cSettings: [
                .define("OPUS_BUILD"),
                .define("FLOAT"),
                .define("VAR_ARRAYS"),
                .define("PACKAGE_VERSION", to: "\"1.5.2\""),
                .define("HAVE_LRINT"),
                .define("HAVE_LRINTF"),
                .define("HAVE_ALLOCA_H"),
                .headerSearchPath("vendor/include"),
                .headerSearchPath("vendor"),
                .headerSearchPath("vendor/celt"),
                .headerSearchPath("vendor/silk"),
                .headerSearchPath("vendor/silk/float"),
            ]
        ),
        .target(name: "CAudioRing", path: "CAudioRing", publicHeadersPath: "include",
                cSettings: [.unsafeFlags(["-std=c11", "-fblocks"]) ]),
        .target(name: "DeskFuseCore", dependencies: ["CSQLite", "COpus"], path: "DeskFuseCore"),
        .target(name: "DeskFuseAppSupport", dependencies: ["DeskFuseCore", "CAudioRing"], path: "DeskFuseAppSupport"),
        .target(name: "DeskFuseOCR", dependencies: ["DeskFuseCore"], path: "DeskFuseOCR"),
        .executableTarget(name: "DeskFuseOCRWorker", dependencies: ["DeskFuseCore", "DeskFuseOCR"], path: "DeskFuseOCRWorker"),
        .executableTarget(name: "DeskFuseClipboardWorker", dependencies: ["DeskFuseCore"], path: "DeskFuseClipboardWorker"),
        .executableTarget(name: "DeskFuseApp", dependencies: ["DeskFuseCore", "DeskFuseAppSupport"], path: "DeskFuseApp", resources: [.copy("Resources")]),
        .executableTarget(name: "WindowsInteropHarness", dependencies: ["DeskFuseCore", "DeskFuseAppSupport"], path: "Tests/WindowsInteropHarness"),
        .executableTarget(name: "RemoteDesktopPoC", dependencies: ["DeskFuseCore", "DeskFuseAppSupport"], path: "Tests/RemoteDesktopPoC"),
        .executableTarget(name: "DeskFuseMigrationTool", dependencies: ["DeskFuseCore"], path: "DeskFuseMigrationTool"),
        .executableTarget(name: "DeskFuseHIDRecoveryHelper", dependencies: ["DeskFuseCore"], path: "DeskFuseHIDRecoveryHelper"),
        .executableTarget(name: "DeskFuseUpdateHelper", dependencies: ["DeskFuseCore", "DeskFuseAppSupport"], path: "DeskFuseUpdateHelper"),
        .executableTarget(name: "DeskFuseCLI", dependencies: ["DeskFuseCore"], path: "DeskFuseCLI"),
        .testTarget(name: "DeskFuseAppTests", dependencies: ["DeskFuseApp", "DeskFuseAppSupport", "DeskFuseCore"], path: "Tests/DeskFuseAppTests"),
        .testTarget(name: "DeskFuseCoreTests", dependencies: ["DeskFuseCore"], path: "Tests/DeskFuseCoreTests"),
        .testTarget(name: "DeskFuseAppSupportTests", dependencies: ["DeskFuseCore", "DeskFuseAppSupport", "DeskFuseOCR", "DeskFuseOCRWorker"], path: "Tests/DeskFuseAppSupportTests"),
    ],
    swiftLanguageModes: [.v6]
)
