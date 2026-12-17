import CryptoKit
import DeskFuseCore
import Foundation
import Security

/// A new exchange for every RFCOMM or TCP connection. Neither a Bluetooth
/// address nor the name advertised by an SDP service is a DeskFuse identity.
@MainActor
public final class BluetoothMicWire {
    public enum Failure: Error { case invalidFrame, authentication, disconnected }
    private let identity: NativeIdentity
    private let peer: DeviceID
    private let ephemeral = P256.KeyAgreement.PrivateKey()
    private let localRole: UInt8
    private let remoteRole: UInt8
    private var signer: P256.Signing.PublicKey?
    private var transcript = Data()
    private var outbound: Direction?
    private var inbound: Direction?
    public let hello: Data
    public private(set) var authenticated = false

    public init(identity: NativeIdentity, peer: DeviceID, provider: Bool) throws {
        self.identity = identity
        self.peer = peer
        localRole = provider ? 1 : 2
        remoteRole = provider ? 2 : 1
        guard let key = SecKeyCopyPublicKey(identity.privateKey) else { throw Failure.authentication }
        hello = try CertificatePin.subjectPublicKeyInfo(key) + ephemeral.publicKey.derRepresentation
    }

    /// First flight returns the proof to send. Second verifies the peer proof.
    public func handshake(_ bytes: Data) throws -> Data? {
        guard !authenticated else { throw Failure.invalidFrame }
        if let signer {
            let proof = try P256.Signing.ECDSASignature(derRepresentation: bytes)
            guard signer.isValidSignature(proof, for: transcript + Data([remoteRole])) else {
                throw Failure.authentication
            }
            authenticated = true
            return nil
        }
        guard bytes.count == 182, Array(SHA256.hash(data: bytes.prefix(91))) == peer.spkiSHA256 else {
            throw Failure.authentication
        }
        signer = try P256.Signing.PublicKey(derRepresentation: bytes.prefix(91))
        let remote = try P256.KeyAgreement.PublicKey(derRepresentation: Data(bytes.suffix(91)))
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: remote)
        transcript = Data("DFBM1".utf8) + (localRole == 1 ? hello + bytes : bytes + hello)
        let salt = Data(SHA256.hash(data: transcript))
        func direction(_ role: UInt8) -> Direction {
            Direction(key: secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                sharedInfo: Data([role]), outputByteCount: 32))
        }
        outbound = direction(localRole)
        inbound = direction(remoteRole)
        guard let proof = SecKeyCreateSignature(identity.privateKey, .ecdsaSignatureMessageX962SHA256,
            (transcript + Data([localRole])) as CFData, nil) else { throw Failure.authentication }
        return proof as Data
    }

    private final class Direction {
        let key: SymmetricKey
        var sequence: UInt64 = 0
        init(key: SymmetricKey) { self.key = key }
        func nextNonce() throws -> AES.GCM.Nonce {
            guard sequence != .max else { throw Failure.invalidFrame }
            var value = sequence.bigEndian
            sequence += 1
            return try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + withUnsafeBytes(of: &value) { Data($0) })
        }
    }

    public func seal(_ message: Data) throws -> Data {
        guard authenticated, let outbound else { throw Failure.authentication }
        let box = try AES.GCM.seal(message, using: outbound.key, nonce: outbound.nextNonce())
        return box.ciphertext + box.tag
    }

    public func open(_ bytes: Data) throws -> Data {
        guard authenticated, let inbound, bytes.count > 16 else { throw Failure.invalidFrame }
        let box = try AES.GCM.SealedBox(nonce: inbound.nextNonce(), ciphertext: bytes.dropLast(16), tag: bytes.suffix(16))
        return try AES.GCM.open(box, using: inbound.key)
    }
}
