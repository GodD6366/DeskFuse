import Foundation

/// File-name rules shared by source import, rename, ZIP and image output.
/// Names are compared after Unicode normalization and case folding because the
/// default macOS volume rejects only case-insensitive collisions.
enum WorkflowNames {
    static let maximumComponentBytes = 255

    static func normalized(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping
    }

    static func isSafeComponent(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..",
              name.utf8.count <= maximumComponentBytes,
              !name.contains("/"), !name.contains("\\") else {
            return false
        }
        return !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func collisionKey(_ name: String) -> String {
        normalized(name).folding(
            options: [.caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    /// Splits at the final extension, so `archive.tar.gz` keeps `tar` as its
    /// base. Hidden names such as `.env` have no extension.
    static func split(_ name: String) -> (base: String, extension: String) {
        let value = name as NSString
        let suffix = value.pathExtension
        guard !suffix.isEmpty else { return (name, "") }
        return (value.deletingPathExtension, suffix)
    }

    static func compose(base: String, extension suffix: String) -> String {
        suffix.isEmpty ? base : "\(base).\(suffix)"
    }

    /// Returns `base.ext`, then `base 2.ext`, `base 3.ext` until the
    /// case-insensitive key is unused. The returned name is recorded in
    /// `taken`.
    static func unique(
        base: String,
        extension suffix: String,
        taken: inout Set<String>
    ) throws -> String {
        var candidate = compose(base: base, extension: suffix)
        guard isSafeComponent(candidate) else { throw WorkflowError.unsafeFileName }
        if taken.insert(collisionKey(candidate)).inserted { return candidate }
        for number in 2...100_000 {
            candidate = compose(base: "\(base) \(number)", extension: suffix)
            guard isSafeComponent(candidate) else { throw WorkflowError.unsafeFileName }
            if taken.insert(collisionKey(candidate)).inserted { return candidate }
        }
        throw WorkflowError.capacityExceeded
    }

    static func isImageExtension(_ name: String) -> Bool {
        switch split(name).extension.lowercased() {
        case "png", "jpg", "jpeg", "webp", "heic", "heif", "tif", "tiff", "gif", "bmp":
            return true
        default:
            return false
        }
    }
}
