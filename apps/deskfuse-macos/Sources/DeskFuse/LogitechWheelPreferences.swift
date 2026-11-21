import Foundation

/// Local hardware preferences, keyed by the same HID++ name used by the wheel API.
/// Identically named mice share a preference; receiver slot numbers are not stable identities.
@MainActor
final class LogitechWheelPreferences {
    private static let key = "mouse.wheelModes"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var modes: [String: Bool] { defaults.dictionary(forKey: Self.key) as? [String: Bool] ?? [:] }
    var isEmpty: Bool { modes.isEmpty }

    func save(name: String, freespin: Bool) {
        var values = modes
        values[name] = freespin
        defaults.set(values, forKey: Self.key)
    }

    /// A failed restore remains pending. Observations never become saved preferences.
    func restore(name: String, current: Bool,
                 apply: (Bool) async -> Bool) async -> Bool {
        guard let preferred = modes[name] else { return true }
        if current == preferred { return true }
        return await apply(preferred)
    }
}
