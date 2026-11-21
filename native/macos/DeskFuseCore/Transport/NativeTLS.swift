import Foundation
import Network
import Security

public enum NativeTransport: String, Codable, Sendable { case tcp, quic }

public enum ConnectionPurpose: String, Sendable {
    case pairing, main, bulk

    public func alpn(for transport: NativeTransport) -> String {
        switch (self, transport) {
        case (.pairing, .quic): "deskfuse/2-pair"
        case (.pairing, .tcp): "deskfuse/2-pair-tcp"
        case (.main, .quic): "deskfuse/2"
        case (.main, .tcp): "deskfuse/2-tcp"
        case (.bulk, .quic): "deskfuse/2-bulk"
        case (.bulk, .tcp): "deskfuse/2-tcp"
        }
    }
}

public enum PeerAuthentication: Sendable {
    case pinned(DeviceID)
    /// Explicitly opened by local UI; the app must still restrict ALL traffic to
    /// pairing messages and close its listener at this deadline.
    case pairingWindow(deadline: ContinuousClock.Instant)
}

public enum TLSVerification: Sendable {
    case accepted(DeviceID)
    case rejected(String)
}

public enum NativeTLS {
    private static let verificationQueue = DispatchQueue(label: "cc.godd.deskfuse.v2.tls-verification")

    public static func parameters(
        transport: NativeTransport, purpose: ConnectionPurpose, identity: NativeIdentity?,
        peer: PeerAuthentication, observer: @escaping @Sendable (TLSVerification) -> Void = { _ in }
    ) throws -> NWParameters {
        if case .pairingWindow = peer, purpose != .pairing { throw PairingError.invalidState }
        let options: sec_protocol_options_t
        let parameters: NWParameters
        switch transport {
        case .tcp:
            let tls = NWProtocolTLS.Options()
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            options = tls.securityProtocolOptions
            sec_protocol_options_add_tls_application_protocol(options, purpose.alpn(for: transport))
            parameters = NWParameters(tls: tls, tcp: tcp)
        case .quic:
            let quic = NWProtocolQUIC.Options(alpn: [purpose.alpn(for: transport)])
            quic.direction = .bidirectional
            quic.idleTimeout = 10_000
            quic.initialMaxData = 8 * 1024 * 1024
            quic.initialMaxStreamsBidirectional = 64
            quic.initialMaxStreamDataBidirectionalLocal = 256 * 1024
            quic.initialMaxStreamDataBidirectionalRemote = 256 * 1024
            quic.maxDatagramFrameSize = 1100
            options = quic.securityProtocolOptions
            parameters = NWParameters(quic: quic)
        }
        if let identity { sec_protocol_options_set_local_identity(options, identity.securityIdentity) }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        // No application bytes are sent before .ready; disabling tickets/resumption
        // also removes the resumption path on which TLS 1.3 early data depends.
        sec_protocol_options_set_verify_block(options, { _, trust, completion in
            do {
                let native = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let certificates = SecTrustCopyCertificateChain(native) as? [SecCertificate],
                      certificates.count == 1, let certificate = certificates.first else {
                    throw IdentityError.invalidCertificate
                }
                let expected: DeviceID?
                switch peer {
                case let .pinned(pin): expected = pin
                case let .pairingWindow(deadline):
                    guard ContinuousClock.now < deadline else { throw PairingError.expired }
                    expected = nil
                }
                let pin = try CertificatePin.validate(SecCertificateCopyData(certificate) as Data, expected: expected)
                observer(.accepted(pin))
                completion(true)
            } catch {
                observer(.rejected(String(describing: error)))
                completion(false)
            }
        }, verificationQueue)
        return parameters
    }
}
