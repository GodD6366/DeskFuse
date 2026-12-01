import Foundation

/// Single source of truth for the native app's bundle identity, display name,
/// private identity key file, and isolated data directories.
///
/// The production bundle uses `com.deskfuse.app` (matching v1 and the audio
/// broker Team signing requirement), stores v2 data in `DeskFuse-v2` so v1's
/// `DeskFuse` directory remains untouched for first-launch migration and safe
/// rollback, and persists the device's P-256 identity in a private `0600` file
/// (`identity.p256.key`) inside `baseDataDirectory()` without touching Keychain.
///
/// Unbundled CLI runs and isolated dev builds stay on
/// `cc.godd.deskfuse.v2.development` and `DeskFuse-v2-Development`.
public enum NativeAppIdentity {
    public static let productionBundleID = "com.deskfuse.app"
    public static let developmentBundleID = "cc.godd.deskfuse.v2.development"

    public static var currentBundleID: String {
        Bundle.main.bundleIdentifier ?? developmentBundleID
    }

    public static var isProduction: Bool {
        currentBundleID == productionBundleID
    }

    public static var displayName: String {
        isProduction ? "DeskFuse" : "DeskFuse Native Dev"
    }

    public static var baseDataDirectoryName: String {
        isProduction ? "DeskFuse-v2" : "DeskFuse-v2-Development"
    }

    public static let legacyDataDirectoryName = "DeskFuse"
    public static let identityKeyFileName = "identity.p256.key"

    public static func baseDataDirectory() -> URL {
        applicationSupportDirectory().appendingPathComponent(baseDataDirectoryName, isDirectory: true)
    }

    public static func identityKeyFileURL(base: URL? = nil) -> URL {
        (base ?? baseDataDirectory()).appendingPathComponent(identityKeyFileName)
    }

    public static func legacyDataDirectory() -> URL {
        applicationSupportDirectory().appendingPathComponent(legacyDataDirectoryName, isDirectory: true)
    }

    private static func applicationSupportDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
}
