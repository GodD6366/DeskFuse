import Darwin
import DeskFuseAppSupport
import Foundation
import Testing

struct NativeAppInstallationTests {
    @Test func distributionLaunchesOutsideApplicationsEnterInstaller() {
        let production = NativeAppIdentity.productionBundleID
        let userApp = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/DeskFuse.app")
        for path in ["/Users/test/Downloads/DeskFuse.app", "/Volumes/DeskFuse/DeskFuse.app",
                     "/private/var/folders/AppTranslocation/test/d/DeskFuse.app"] {
            let bundle = URL(fileURLWithPath: path)
            #expect(NativeAppInstallation.requiresInstallation(bundleURL: bundle, bundleIdentifier: production))
            #expect(!NativeAppInstallation.requiresInstallation(bundleURL: bundle, bundleIdentifier: NativeAppIdentity.developmentBundleID))
        }
        for bundle in [URL(fileURLWithPath: "/Applications/DeskFuse.app"), userApp] {
            #expect(!NativeAppInstallation.requiresInstallation(bundleURL: bundle, bundleIdentifier: production))
        }
        #expect(!NativeAppInstallation.requiresInstallation(bundleURL: URL(fileURLWithPath: "/build/DeskFuseNativeApp"), bundleIdentifier: nil))
    }

    @Test(arguments: [false, true]) func installsSignedBundleWithoutChangingDownload(replacing: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try makeBundle(at: fixture.source, version: "new")
        if replacing { try makeBundle(at: fixture.target, version: "old") }
        let executable = "Contents/MacOS/fixture"
        for url in [fixture.source, fixture.source.appendingPathComponent(executable)] {
            try NativeUpdateInstaller.runCommand("/usr/bin/xattr", ["-w", "com.apple.quarantine", "00c2;00000000;DeskFuseTest;", url.path])
        }
        try NativeUpdateInstaller.runCommand("/usr/bin/xattr", ["-w", "com.deskfuse.fixture", "preserved", fixture.source.path])

        try await NativeAppInstallation.install(source: fixture.source, destination: fixture.target)

        #expect(try version(of: fixture.target) == "new")
        #expect(try version(of: fixture.source) == "new")
        #expect(hasQuarantine(fixture.source))
        #expect(!hasQuarantine(fixture.target))
        #expect(!hasQuarantine(fixture.target.appendingPathComponent(executable)))
        let attribute = try NativeUpdateInstaller.runCommand("/usr/bin/xattr", ["-p", "com.deskfuse.fixture", fixture.target.path])
        #expect(attribute.stdout.trimmingCharacters(in: .newlines) == "preserved")
        try NativeUpdateInstaller.runCommand("/usr/bin/codesign", ["--verify", "--deep", "--strict", fixture.target.path])
    }

    @Test func damagedSourceDoesNotReplaceInstalledCopy() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try makeBundle(at: fixture.source, version: "new")
        try makeBundle(at: fixture.target, version: "old")
        try Data("tampered".utf8).write(to: fixture.source.appendingPathComponent("Contents/Resources/version"))

        await #expect(throws: NativeAppInstallation.Failure.self) {
            try await NativeAppInstallation.install(source: fixture.source, destination: fixture.target)
        }
        #expect(try version(of: fixture.target) == "old")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: fixture.target.deletingLastPathComponent().path)
        #expect(Set(siblings) == ["DeskFuse.app", ".deskfuse-install.lock"])
    }

    @Test func refusesToReplaceAnotherAppOrSymbolicLink() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        let other = fixture.target.deletingLastPathComponent().appendingPathComponent("Other.app")
        try makeBundle(at: fixture.source, version: "new")
        try makeBundle(at: fixture.target, version: "foreign", identifier: NativeAppIdentity.developmentBundleID)
        await #expect(throws: NativeAppInstallation.Failure.invalidDestination) {
            try await NativeAppInstallation.install(source: fixture.source, destination: fixture.target)
        }
        try manager.moveItem(at: fixture.target, to: other)
        try manager.createSymbolicLink(at: fixture.target, withDestinationURL: other)
        await #expect(throws: NativeAppInstallation.Failure.invalidDestination) {
            try await NativeAppInstallation.install(source: fixture.source, destination: fixture.target)
        }
        #expect(try version(of: other) == "foreign")
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DeskFuseInstallerTest-\(UUID())")
        var source: URL { root.appendingPathComponent("Downloads/DeskFuse.app") }
        var target: URL { root.appendingPathComponent("Applications/DeskFuse.app") }

        init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    private func makeBundle(at url: URL, version: String, identifier: String = NativeAppIdentity.productionBundleID) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        try manager.createDirectory(at: url.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        try manager.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: url.appendingPathComponent("Contents/MacOS/fixture"))
        let info = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "fixture", "CFBundlePackageType": "APPL", "CFBundleVersion": "1"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        try Data(version.utf8).write(to: url.appendingPathComponent("Contents/Resources/version"))
        try NativeUpdateInstaller.runCommand("/usr/bin/codesign", ["--force", "--sign", "-", url.path])
    }

    private func version(of bundle: URL) throws -> String {
        try String(contentsOf: bundle.appendingPathComponent("Contents/Resources/version"), encoding: .utf8)
    }

    private func hasQuarantine(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }
}
