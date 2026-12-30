import Darwin
@testable import DeskFuseAppSupport
import DeskFuseCore
import Foundation
import Testing

@Suite("Native app identity")
struct NativeAppIdentityTests {
    @Test func fileBackedIdentityPersistsAcrossReloadsAndRejectsSymlinks() throws {
        #expect(NativeAppIdentity.productionBundleID == "com.deskfuse.app")
        #expect(NativeAppIdentity.developmentBundleID == "cc.godd.deskfuse.v2.development")

        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let keyFile = NativeAppIdentity.identityKeyFileURL(base: root)

        let first = try NativeIdentity.loadOrCreate(fileURL: keyFile)
        let second = try NativeIdentity.loadOrCreate(fileURL: keyFile)
        #expect(first.deviceID == second.deviceID)

        let attrs = try FileManager.default.attributesOfItem(atPath: keyFile.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let link = root.appendingPathComponent("symlink.key")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: keyFile)
        #expect(throws: IdentityError.keyCreation) {
            _ = try NativeIdentity.loadOrCreate(fileURL: link)
        }
    }

    @Test @MainActor func inputLockRejectsAnotherCopyUntilReleased() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try NativeInputStackLease(directory: root)
        #expect(throws: NativeInputStackError.alreadyInUse) { try NativeInputStackLease(directory: root) }
        first.close()
        try NativeInputStackLease(directory: root).close()
    }

    @Test func invalidDirectorySelectionCannotReinitializeOrRedirectTheStore() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let selector = root.appendingPathComponent("RuntimeSelection")
        let parent = root.appendingPathComponent("Imported")
        for dir in [selector, parent] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let id = UUID().uuidString.lowercased()
        let file = selector.appendingPathComponent("active.json")
        let target = parent.appendingPathComponent(id)
        let selection = Data(#"{"schema":1,"active":"\#(id)","activeKind":"reviewed"}"#.utf8)
        try selection.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try NativeDataDirectory.active(in: root) }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: selector)
        #expect(throws: (any Error).self) { try NativeDataDirectory.active(in: root) }
        #expect(try Data(contentsOf: file) == selection)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deskfuse-app-identity-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }
}
