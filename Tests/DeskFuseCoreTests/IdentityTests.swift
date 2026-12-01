import CryptoKit
import Foundation
import Security
import Testing
@testable import DeskFuseCore

@Suite("Native P-256 identity")
struct IdentityTests {
    @Test func certificatePinsTheStandardSPKINotCertificateBytes() throws {
        let now = Date()
        let identity = try NativeIdentity.ephemeral(now: now)
        let renewed = try identity.renewed(now: now.addingTimeInterval(60))
        #expect(identity.deviceID == renewed.deviceID)
        #expect(identity.certificateDER != renewed.certificateDER)
        #expect(Array(SHA256.hash(data: identity.certificateDER)) != identity.deviceID.spkiSHA256)
        #expect(try CertificatePin.validate(identity.certificateDER, expected: identity.deviceID, now: now) == identity.deviceID)
        var key: SecKey?
        // The platform must bind this certificate to exactly this key.
        let native = try #require(SecIdentityCreate(nil, identity.certificate, identity.privateKey))
        #expect(SecIdentityCopyPrivateKey(native, &key) == errSecSuccess)
        #expect(key != nil)
    }

    @Test func replacementKeyAndWrongPinAreRejected() throws {
        let first = try NativeIdentity.ephemeral()
        let replacement = try NativeIdentity.ephemeral()
        #expect(first.deviceID != replacement.deviceID)
        #expect(throws: IdentityError.pinMismatch) {
            try CertificatePin.validate(replacement.certificateDER, expected: first.deviceID)
        }
        #expect(SecIdentityCreate(nil, first.certificate, replacement.privateKey) == nil)
    }

    @Test func expiredAndFutureCertificatesFailDespiteTrustedAnchor() throws {
        let now = Date()
        let identity = try NativeIdentity.ephemeral(now: now, lifetime: 60)
        #expect(throws: IdentityError.certificateExpired) {
            try CertificatePin.validate(identity.certificateDER, expected: identity.deviceID, now: now.addingTimeInterval(61))
        }
        #expect(throws: IdentityError.certificateNotYetValid) {
            try CertificatePin.validate(identity.certificateDER, expected: identity.deviceID, now: now.addingTimeInterval(-301))
        }
    }

    @Test func corruptedSelfSignatureIsRejectedEvenWhenPinned() throws {
        let identity = try NativeIdentity.ephemeral()
        var corrupted = identity.certificateDER
        corrupted[corrupted.count - 1] ^= 1
        #expect(throws: (any Error).self) {
            try CertificatePin.validate(corrupted, expected: identity.deviceID)
        }
    }

    @Test func allFingerprintBytesAreRequired() throws {
        let identity = try NativeIdentity.ephemeral()
        #expect(try DeviceID(fullFingerprint: identity.deviceID.displayFingerprint) == identity.deviceID)
        #expect(try DeviceID(fullFingerprint: identity.deviceID.fingerprint.lowercased()) == identity.deviceID)
        #expect(throws: IdentityError.invalidFingerprint) { try DeviceID(fullFingerprint: "123456") }
        #expect(throws: IdentityError.invalidFingerprint) { try DeviceID(fullFingerprint: String(repeating: "Ｇ", count: 64)) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(DeviceID.self, from: Data("[1,2]".utf8)) }
    }

    @Test func malformedCertificatesCannotEscapeBounds() throws {
        for bytes in [Data(), Data([0x30, 0x80]), Data([0x30, 0xFF, 0xFF, 0xFF]), Data(repeating: 0, count: 16_385)] {
            #expect(throws: (any Error).self) { try CertificatePin.validate(bytes, expected: nil) }
        }
    }
}
