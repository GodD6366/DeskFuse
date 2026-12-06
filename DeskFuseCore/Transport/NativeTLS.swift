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

    /// Re-read this ready socket's certificate rather than correlating a listener's
    /// shared verify observer with an accepted connection. TLS parameters must
    /// still require peer authentication; this is the application binding check.
    public static func authenticatedTCPPeer(_ connection: NWConnection, expected: DeviceID?, purpose: ConnectionPurpose = .main) throws -> DeviceID {
        try authenticatedPeer(connection, transport: .tcp, expected: expected, purpose: purpose)
    }
    public static func authenticatedPeer(_ connection: NWConnection, transport: NativeTransport, expected: DeviceID?, purpose: ConnectionPurpose = .main) throws -> DeviceID {
        guard expected != nil || purpose == .pairing else { throw PairingError.invalidState }
        let metadata: sec_protocol_metadata_t
        switch transport {
        case .tcp:
            guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { throw ControlProtocolError.incompatible }
            metadata = tls.securityProtocolMetadata
        case .quic:
            guard let quic = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata else { throw ControlProtocolError.incompatible }
            metadata = quic.securityProtocolMetadata
        }
        return try authenticatedSecurity(metadata, expected: expected, purpose: purpose, transport: transport)
    }
    private static func authenticatedSecurity(_ metadata: sec_protocol_metadata_t, expected: DeviceID?, purpose: ConnectionPurpose, transport: NativeTransport) throws -> DeviceID {
        guard let alpn = sec_protocol_metadata_get_negotiated_protocol(metadata), String(cString: alpn) == purpose.alpn(for: transport),
              sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata) == .TLSv13 else { throw ControlProtocolError.incompatible }
        var certificates: [Data] = []
        let accessible = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            let native = sec_certificate_copy_ref(certificate).takeRetainedValue()
            certificates.append(SecCertificateCopyData(native) as Data)
        }
        guard accessible, certificates.count == 1, let certificate = certificates.first else { throw IdentityError.invalidCertificate }
        return try CertificatePin.validate(certificate, expected: expected)
    }

    /// Bind this exact native QUIC flow to the selected peer. A verify callback
    /// from a listener shared across connections cannot establish this binding.
    static func authenticatedQUICPeer(_ connection: nw_connection_t, expected: DeviceID, purpose: ConnectionPurpose = .main) throws -> DeviceID {
        guard let metadata = nw_connection_copy_protocol_metadata(connection, nw_protocol_copy_quic_definition()) else { throw ControlProtocolError.incompatible }
        return try authenticatedSecurity(nw_quic_copy_sec_protocol_metadata(metadata), expected: expected, purpose: purpose, transport: .quic)
    }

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
            if purpose == .main {
                quic.maxDatagramFrameSize = 1100
            }
            options = quic.securityProtocolOptions
            parameters = NWParameters(quic: quic)
        }
        configure(options, identity: identity?.securityIdentity, peer: peer, observer: observer)
        enforceIPv4(parameters)
        return parameters
    }

    /// The public Network C API exposes nw_quic_get_stream_type on macOS 12+;
    /// the Swift overlay does not expose that metadata field. Use the native C
    /// objects when routing incoming Datagram vs Stream, without private bridging.
    public static func quicParameters(
        purpose: ConnectionPurpose, identity: NativeIdentity, peer: PeerAuthentication,
        observer: @escaping @Sendable (TLSVerification) -> Void = { _ in }
    ) throws -> nw_parameters_t {
        if case .pairingWindow = peer, purpose != .pairing { throw PairingError.invalidState }
        let localIdentity = identity.securityIdentity
        let parameters = nw_parameters_create_quic({ options in
            purpose.alpn(for: .quic).withCString { nw_quic_add_tls_application_protocol(options, $0) }
            nw_quic_set_stream_is_unidirectional(options, false)
            nw_quic_set_idle_timeout(options, 10_000)
            nw_quic_set_initial_max_data(options, 16 * 1024 * 1024)
            nw_quic_set_initial_max_streams_bidirectional(options, 64)
            nw_quic_set_initial_max_stream_data_bidirectional_local(options, 2 * 1024 * 1024)
            nw_quic_set_initial_max_stream_data_bidirectional_remote(options, 2 * 1024 * 1024)
            nw_quic_set_initial_max_stream_data_unidirectional(options, 2 * 1024 * 1024)
            if purpose == .main {
                nw_quic_set_max_datagram_frame_size(options, 1100)
            }
            configure(nw_quic_copy_sec_protocol_options(options), identity: localIdentity, peer: peer, observer: observer)
        })
        enforceIPv4(parameters)
        return parameters
    }

    static func enforceIPv4(_ parameters: NWParameters) {
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
    }

    static func enforceIPv4(_ parameters: nw_parameters_t) {
        let stack = nw_parameters_copy_default_protocol_stack(parameters)
        if let ip = nw_protocol_stack_copy_internet_protocol(stack) {
            nw_ip_options_set_version(ip, nw_ip_version_4)
        }
    }

    private static func configure(
        _ options: sec_protocol_options_t, identity: sec_identity_t?, peer: PeerAuthentication,
        observer: @escaping @Sendable (TLSVerification) -> Void
    ) {
        if let identity { sec_protocol_options_set_local_identity(options, identity) }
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
    }
}
