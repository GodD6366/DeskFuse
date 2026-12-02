import CryptoKit
import Foundation

/// Build metadata emitted into `DeskFuseAudioBroker.build.json` and persisted on
/// install at `/Library/Application Support/DeskFuseV2Audio/installed.build.json`.
public struct NativeAudioBuildMetadata: Equatable, Sendable {
    public let brokerSHA256: String?
    public let driverSHA256: String?
    public let contentSHA256: String?
    public let appRequirement: String?
    public let coreRequirement: String?

    public init(
        brokerSHA256: String?,
        driverSHA256: String?,
        contentSHA256: String?,
        appRequirement: String?,
        coreRequirement: String?
    ) {
        self.brokerSHA256 = brokerSHA256
        self.driverSHA256 = driverSHA256
        self.contentSHA256 = contentSHA256
        self.appRequirement = appRequirement
        self.coreRequirement = coreRequirement
    }

    public static func decode(from data: Data) -> Self? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return Self(
            brokerSHA256: hex64(json["broker_sha256"]),
            driverSHA256: hex64(json["driver_sha256"]),
            contentSHA256: hex64(json["content_sha256"]),
            appRequirement: json["app_requirement"] as? String,
            coreRequirement: json["core_requirement"] as? String
        )
    }

    public static func load(from url: URL) -> Self? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(from: data)
    }

    private static func hex64(_ raw: Any?) -> String? {
        guard let value = raw as? String, value.count == 64,
              value.unicodeScalars.allSatisfy({
                  ("0"..."9").contains($0) || ("a"..."f").contains($0)
              }) else {
            return nil
        }
        return value
    }
}

public enum NativeAudioComponentMatch: Equatable, Sendable {
    /// Installed binaries and plists match the bundled files byte-for-byte.
    case exactBytes
    /// Installed binaries match `installed.build.json` digests, pass code-signing
    /// validation, and share the exact `content_sha256`, signing requirements, and
    /// plists with the bundled build (ignoring codesign timestamps and `LC_UUID`).
    case contentFingerprint
    /// Bundled components genuinely differ from what is installed.
    case upgradeAvailable(brokerMatches: Bool, plistMatches: Bool, driverMatches: Bool)

    public var isUpToDate: Bool {
        switch self {
        case .exactBytes, .contentFingerprint: true
        case .upgradeAvailable: false
        }
    }
}

public enum NativeAudioComponentVersion {
    public static func evaluate(
        installedBrokerSHA256: String?,
        bundledBrokerSHA256: String?,
        installedPlistMatches: Bool,
        installedDriverBinarySHA256: String?,
        bundledDriverBinarySHA256: String?,
        installedDriverInfoMatches: Bool,
        installedMetadata: NativeAudioBuildMetadata?,
        bundledMetadata: NativeAudioBuildMetadata?,
        installedCodeSignaturesValid: Bool
    ) -> NativeAudioComponentMatch {
        let brokerBytesMatch = installedBrokerSHA256 != nil && installedBrokerSHA256 == bundledBrokerSHA256
        let driverBytesMatch = installedDriverBinarySHA256 != nil
            && installedDriverBinarySHA256 == bundledDriverBinarySHA256
            && installedDriverInfoMatches

        if brokerBytesMatch && installedPlistMatches && driverBytesMatch {
            return .exactBytes
        }

        if installedCodeSignaturesValid,
           installedPlistMatches,
           installedDriverInfoMatches,
           let installedMetadata,
           let bundledMetadata,
           let installedContent = installedMetadata.contentSHA256,
           let bundledContent = bundledMetadata.contentSHA256,
           installedContent == bundledContent,
           installedMetadata.appRequirement == bundledMetadata.appRequirement,
           installedMetadata.coreRequirement == bundledMetadata.coreRequirement,
           let recordedBroker = installedMetadata.brokerSHA256,
           recordedBroker == installedBrokerSHA256 {
            let driverVerified: Bool
            if let recordedDriver = installedMetadata.driverSHA256 {
                driverVerified = recordedDriver == installedDriverBinarySHA256
            } else {
                driverVerified = installedDriverBinarySHA256 != nil
            }
            if driverVerified {
                return .contentFingerprint
            }
        }

        return .upgradeAvailable(
            brokerMatches: brokerBytesMatch,
            plistMatches: installedPlistMatches,
            driverMatches: driverBytesMatch
        )
    }

    public static func sha256Hex(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
