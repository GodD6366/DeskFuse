import CryptoKit
import Darwin
import Foundation
import Security

public enum IdentityError: Error, Equatable {
    case security(OSStatus)
    case keyCreation, unsupportedKey, invalidCertificate, invalidFingerprint, pinMismatch
    case certificateExpired, certificateNotYetValid, certificateSignature, invalidValidity
    case invalidSessionParameters
}

extension DeviceID: Codable {
    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode([UInt8].self)
        try self.init(spkiSHA256: value)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(spkiSHA256)
    }

    public var fingerprint: String { spkiSHA256.map { String(format: "%02X", $0) }.joined() }

    public var displayFingerprint: String {
        stride(from: 0, to: 32, by: 4).map { start in
            spkiSHA256[start..<(start + 4)].map { String(format: "%02X", $0) }.joined()
        }.joined(separator: " ")
    }

    public init(fullFingerprint: String) throws {
        let compact = fullFingerprint.filter { !$0.isWhitespace && $0 != ":" }
        guard compact.utf8.count == 64, compact.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw IdentityError.invalidFingerprint
        }
        let chars = Array(compact)
        var bytes: [UInt8] = []
        for offset in stride(from: 0, to: 64, by: 2) {
            guard let byte = UInt8(String(chars[offset...offset + 1]), radix: 16) else {
                throw IdentityError.invalidFingerprint
            }
            bytes.append(byte)
        }
        try self.init(spkiSHA256: bytes)
    }
}

/// Native software P-256 path also works without Secure Enclave. Private key bytes
/// never leave Security.framework. Certificate renewal reuses the same key/SPKI.
/// This type stays on its owner's executor; it does not promise cross-thread safety.
public final class NativeIdentity {
    public let privateKey: SecKey
    public let certificate: SecCertificate
    public let certificateDER: Data
    public let deviceID: DeviceID
    public let securityIdentity: sec_identity_t

    public static func ephemeral(now: Date = Date(), lifetime: TimeInterval = 30 * 86_400) throws -> NativeIdentity {
        let key = try createKey()
        return try NativeIdentity(key: key, now: now, lifetime: lifetime)
    }

    /// Loads or creates a persistent P-256 identity stored as a private `0600`
    /// ANSI X9.63 key file (no macOS Keychain prompt or dependency).
    public static func loadOrCreate(fileURL: URL, now: Date = Date()) throws -> NativeIdentity {
        guard fileURL.isFileURL else { throw IdentityError.keyCreation }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lockURL = fileURL.appendingPathExtension("lock")
        let lockFD = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lockFD >= 0 else { throw IdentityError.keyCreation }
        defer { Darwin.close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else { throw IdentityError.keyCreation }

        let readFD = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if readFD >= 0 {
            defer { Darwin.close(readFD) }
            var info = stat()
            guard fstat(readFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_uid == getuid(),
                  info.st_size > 0, info.st_size <= 4096 else {
                throw IdentityError.keyCreation
            }
            var buffer = Data(count: Int(info.st_size))
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(readFD, base, raw.count)
            }
            guard bytesRead == Int(info.st_size) else { throw IdentityError.keyCreation }
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
                kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                kSecAttrKeySizeInBits as String: 256,
            ]
            var error: Unmanaged<CFError>?
            guard let key = SecKeyCreateWithData(buffer as CFData, attributes as CFDictionary, &error) else {
                throw error?.takeRetainedValue() as (any Error)? ?? IdentityError.unsupportedKey
            }
            return try NativeIdentity(key: key, now: now, lifetime: 30 * 86_400)
        }
        guard errno == ENOENT else { throw IdentityError.keyCreation }

        let key = try createKey()
        var exportError: Unmanaged<CFError>?
        guard let rawKey = SecKeyCopyExternalRepresentation(key, &exportError) as Data?, !rawKey.isEmpty else {
            throw exportError?.takeRetainedValue() as (any Error)? ?? IdentityError.keyCreation
        }
        let tempURL = directory.appendingPathComponent(".identity-\(UUID().uuidString.lowercased()).tmp")
        let writeFD = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard writeFD >= 0 else { throw IdentityError.keyCreation }
        var renamed = false
        defer {
            if !renamed { unlink(tempURL.path) }
        }
        do {
            try rawKey.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { throw IdentityError.keyCreation }
                var written = 0
                while written < raw.count {
                    let count = Darwin.write(writeFD, base.advanced(by: written), raw.count - written)
                    guard count > 0 else { throw IdentityError.keyCreation }
                    written += count
                }
            }
            guard fsync(writeFD) == 0 else { throw IdentityError.keyCreation }
        } catch {
            Darwin.close(writeFD)
            throw error
        }
        guard Darwin.close(writeFD) == 0 else { throw IdentityError.keyCreation }
        guard rename(tempURL.path, fileURL.path) == 0 else { throw IdentityError.keyCreation }
        renamed = true
        return try NativeIdentity(key: key, now: now, lifetime: 30 * 86_400)
    }

    public func renewed(now: Date = Date()) throws -> NativeIdentity {
        try NativeIdentity(key: privateKey, now: now, lifetime: 30 * 86_400)
    }

    private static func createKey() throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw error?.takeRetainedValue() as (any Error)? ?? IdentityError.keyCreation
        }
        return key
    }

    init(key: SecKey, now: Date, lifetime: TimeInterval) throws {
        guard now.timeIntervalSince1970.isFinite, lifetime.isFinite, lifetime > 0,
              lifetime <= 31 * 86_400 else { throw IdentityError.invalidValidity }
        privateKey = key
        guard let publicKey = SecKeyCopyPublicKey(key) else { throw IdentityError.unsupportedKey }
        let spki = try CertificatePin.subjectPublicKeyInfo(publicKey)
        deviceID = try DeviceID(spkiSHA256: Array(SHA256.hash(data: spki)))
        let before = now.addingTimeInterval(-300)
        let after = now.addingTimeInterval(lifetime)
        let name = DER.sequence(DER.set(DER.sequence(DER.oid([0x55, 0x04, 0x03]) + DER.value(0x0C, Data("DeskFuse v2".utf8)))))
        let algorithm = DER.sequence(DER.oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        var serial = try SecureRandom.bytes(count: 16)
        serial[0] |= 0x80 // The following zero prefix is then required by DER's signed INTEGER.
        let extensions = DER.value(0xA3, DER.sequence(
            DER.sequence(DER.oid([0x55, 0x1D, 0x13]) + DER.value(1, Data([0xFF])) + DER.value(4, DER.sequence(Data()))) +
            DER.sequence(DER.oid([0x55, 0x1D, 0x0F]) + DER.value(1, Data([0xFF])) + DER.value(4, DER.value(3, Data([7, 0x80])))) +
            DER.sequence(DER.oid([0x55, 0x1D, 0x25]) + DER.value(4, DER.sequence(
                DER.oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]) +
                DER.oid([0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02])
            )))
        ))
        let tbs = DER.sequence(DER.value(0xA0, DER.value(2, Data([2]))) + DER.value(2, Data([0]) + serial) +
                               algorithm + name + DER.sequence(DER.time(before) + DER.time(after)) + name + spki + extensions)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &error) else {
            throw error?.takeRetainedValue() as (any Error)? ?? IdentityError.keyCreation
        }
        certificateDER = DER.sequence(tbs + algorithm + DER.value(3, Data([0]) + (signature as Data)))
        guard let cert = SecCertificateCreateWithData(nil, certificateDER as CFData),
              let identity = SecIdentityCreate(nil, cert, key), let securityIdentity = sec_identity_create(identity) else {
            throw IdentityError.invalidCertificate
        }
        certificate = cert
        self.securityIdentity = securityIdentity
        // Also validate our own generated certificate through the platform parser/trust evaluator.
        _ = try CertificatePin.validate(certificateDER, expected: deviceID, now: now)
    }
}

public enum SecureRandom {
    public static func bytes(count: Int) throws -> Data {
        guard (1...1024).contains(count) else { throw IdentityError.keyCreation }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw IdentityError.security(status) }
        return Data(bytes)
    }
}

public enum CertificatePin {
    /// Standard RFC 5480 id-ecPublicKey + prime256v1 SubjectPublicKeyInfo.
    public static func subjectPublicKeyInfo(_ key: SecKey) throws -> Data {
        guard let attributes = SecKeyCopyAttributes(key) as? [String: Any],
              attributes[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
              attributes[kSecAttrKeySizeInBits as String] as? Int == 256 else { throw IdentityError.unsupportedKey }
        var error: Unmanaged<CFError>?
        guard let bytes = SecKeyCopyExternalRepresentation(key, &error) as Data?, bytes.count == 65, bytes.first == 4 else {
            throw IdentityError.unsupportedKey
        }
        let algorithm = DER.sequence(DER.oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]) +
                                     DER.oid([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]))
        return DER.sequence(algorithm + DER.value(3, Data([0]) + bytes))
    }

    #if os(macOS)
    /// Returns the X.509 validity window using `SecCertificateCopyValues`, which is
    /// available on macOS 10.7+ (used as the macOS 14 fallback for
    /// `SecCertificateCopyNotValidBeforeDate` / `SecCertificateCopyNotValidAfterDate`).
    internal static func validityDatesViaCopyValues(_ cert: SecCertificate) -> (before: Date, after: Date)? {
        let keys = [kSecOIDX509V1ValidityNotBefore, kSecOIDX509V1ValidityNotAfter] as CFArray
        guard let values = SecCertificateCopyValues(cert, keys, nil) as? [CFString: Any],
              let beforeEntry = values[kSecOIDX509V1ValidityNotBefore] as? [CFString: Any],
              let afterEntry = values[kSecOIDX509V1ValidityNotAfter] as? [CFString: Any],
              let beforeSeconds = (beforeEntry[kSecPropertyKeyValue] as? NSNumber)?.doubleValue,
              let afterSeconds = (afterEntry[kSecPropertyKeyValue] as? NSNumber)?.doubleValue else {
            return nil
        }
        return (
            Date(timeIntervalSinceReferenceDate: beforeSeconds),
            Date(timeIntervalSinceReferenceDate: afterSeconds)
        )
    }

    #endif

    private static func validityDates(_ cert: SecCertificate) -> (before: Date, after: Date)? {
        if #available(macOS 15.0, iOS 18.0, *) {
            guard let before = SecCertificateCopyNotValidBeforeDate(cert) as Date?,
                  let after = SecCertificateCopyNotValidAfterDate(cert) as Date? else {
                return nil
            }
            return (before, after)
        }
        #if os(macOS)
        return validityDatesViaCopyValues(cert)
        #else
        return nil
        #endif
    }

    /// Pin verification complements TLS CertificateVerify; this function alone
    /// cannot prove the remote party possesses the corresponding private key.
    public static func validate(_ der: Data, expected: DeviceID?, now: Date = Date()) throws -> DeviceID {
        guard der.count <= 16 * 1024, let cert = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(cert),
              let (before, after) = validityDates(cert) else { throw IdentityError.invalidCertificate }
        let id = try DeviceID(spkiSHA256: Array(SHA256.hash(data: subjectPublicKeyInfo(key))))
        if let expected, id != expected { throw IdentityError.pinMismatch }
        guard before <= now else { throw IdentityError.certificateNotYetValid }
        guard now < after else { throw IdentityError.certificateExpired }
        guard after.timeIntervalSince(before) <= 31 * 86_400 + 300 else { throw IdentityError.invalidValidity }
        // A self-signed certificate used as a trust anchor may skip its own signature
        // check in SecTrust; verify Certificate.signatureValue explicitly as well.
        let fields = try CertificateFields(der)
        let expectedAlgorithm = Data([0x30, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])
        guard fields.algorithm == expectedAlgorithm,
              SecCertificateCopyNormalizedIssuerSequence(cert) == SecCertificateCopyNormalizedSubjectSequence(cert),
              SecKeyVerifySignature(key, .ecdsaSignatureMessageX962SHA256, fields.tbs as CFData,
                                    fields.signature as CFData, nil) else { throw IdentityError.certificateSignature }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else { throw IdentityError.certificateSignature }
        SecTrustSetAnchorCertificates(trust, [cert] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        SecTrustSetNetworkFetchAllowed(trust, false)
        SecTrustSetVerifyDate(trust, now as CFDate)
        guard SecTrustEvaluateWithError(trust, nil) else { throw IdentityError.certificateSignature }
        return id
    }
}

private struct CertificateFields {
    let tbs: Data
    let algorithm: Data
    let signature: Data

    init(_ bytes: Data) throws {
        let bytes = Array(bytes)
        func field(at start: Int, tag: UInt8, limit: Int) throws -> (body: Range<Int>, end: Int) {
            guard start >= 0, start + 2 <= limit, bytes[start] == tag else { throw IdentityError.invalidCertificate }
            var index = start + 2
            var length = Int(bytes[start + 1])
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count > 0, count <= 2, index + count <= limit, bytes[index] != 0 else {
                    throw IdentityError.invalidCertificate
                }
                length = 0
                for _ in 0..<count { length = length << 8 | Int(bytes[index]); index += 1 }
                guard length >= 128 else { throw IdentityError.invalidCertificate }
            }
            guard length <= limit - index else { throw IdentityError.invalidCertificate }
            return (index..<(index + length), index + length)
        }
        let outer = try field(at: 0, tag: 0x30, limit: bytes.count)
        guard outer.end == bytes.count else { throw IdentityError.invalidCertificate }
        let tbs = try field(at: outer.body.lowerBound, tag: 0x30, limit: outer.end)
        let algorithm = try field(at: tbs.end, tag: 0x30, limit: outer.end)
        let signature = try field(at: algorithm.end, tag: 3, limit: outer.end)
        guard signature.end == outer.end, signature.body.count > 1,
              bytes[signature.body.lowerBound] == 0 else { throw IdentityError.invalidCertificate }
        self.tbs = Data(bytes[outer.body.lowerBound..<tbs.end])
        self.algorithm = Data(bytes[tbs.end..<algorithm.end])
        self.signature = Data(bytes[(signature.body.lowerBound + 1)..<signature.end])
    }
}

/// Small certificate encoder, not a general ASN.1 parser or custom cryptography.
/// All keys/signatures and peer certificate parsing are provided by Security.
private enum DER {
    static func value(_ tag: UInt8, _ body: Data) -> Data {
        var length = body.count
        var encoded: [UInt8] = []
        repeat { encoded.insert(UInt8(length & 0xFF), at: 0); length >>= 8 } while length > 0
        let size = body.count < 128 ? Data([UInt8(body.count)]) : Data([0x80 | UInt8(encoded.count)] + encoded)
        return Data([tag]) + size + body
    }
    static func sequence(_ body: Data) -> Data { value(0x30, body) }
    static func set(_ body: Data) -> Data { value(0x31, body) }
    static func oid(_ body: [UInt8]) -> Data { value(6, Data(body)) }
    static func time(_ date: Date) -> Data {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyyyMMddHHmmss'Z'"
        return value(0x18, Data(format.string(from: date).utf8))
    }
}
