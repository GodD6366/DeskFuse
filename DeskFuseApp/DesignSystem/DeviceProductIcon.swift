import AppKit
import Darwin
import SwiftUI

/// Renders the same system-supplied Mac artwork used by Finder and the shipping DeskFuse client.
struct DeviceProductIconView: View {
    let displayName: String
    var modelIdentifier: String? = nil
    var size: CGFloat = 42
    var statusTint: Color? = nil
    @Environment(\.colorScheme) private var scheme

    private var icon: NSImage? {
        DeviceProductIconResolver.image(for: displayName, modelIdentifier: modelIdentifier)
    }

    var body: some View {
        let dotSize = min(12, max(7, size * 0.14))
        let ringWidth: CGFloat = size >= 64 ? 2 : 1.5
        ZStack(alignment: .bottomTrailing) {
            if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: size, height: size)
            } else {
                DFIcon(DeviceProductIconResolver.fallbackIcon(for: displayName), size: size * 0.58)
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
            }

            if let statusTint {
                Circle()
                    .fill(statusTint)
                    .frame(width: dotSize, height: dotSize)
                    .overlay {
                        Circle().stroke(DFPalette.surface(scheme), lineWidth: ringWidth)
                    }
                    .offset(x: 1, y: 1)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel("\(displayName) 设备")
    }
}

enum DeviceProductIconResolver {
    private static let coreTypesResources = URL(filePath: "/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources")
    private nonisolated(unsafe) static let imageCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    static func image(for displayName: String, modelIdentifier: String? = nil) -> NSImage? {
        guard let url = iconURL(for: displayName, modelIdentifier: modelIdentifier) else { return nil }
        let key = url.path as NSString
        if let cached = imageCache.object(forKey: key) {
            return cached
        }
        guard let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = false
        imageCache.setObject(image, forKey: key)
        return image
    }

    static func fallbackIcon(for displayName: String) -> DFLucideIcon {
        let value = normalized(displayName)
        if value.contains("windows") || value.contains("desktop") || value.contains("pc") || value.contains("imac") || value.contains("studio") || value.contains("mini") {
            return .monitor
        }
        return .laptop
    }

    static let localModelIdentifier: String? = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map(UInt8.init)
        return String(decoding: bytes, as: UTF8.self)
    }()

    static func iconURL(for displayName: String, modelIdentifier: String? = nil) -> URL? {
        if let modelIdentifier,
           let url = SystemDeviceIconCatalog.shared.iconURL(for: modelIdentifier) {
            return url
        }

        let value = normalized([displayName, modelIdentifier].compactMap { $0 }.joined(separator: " "))
        let tokens = asciiTokens(value)
        let candidates: [(utType: String, fallbackFile: String?)]
        if value.contains("macbook air") || value.contains("macbookair") {
            candidates = [("com.apple.macbookair-13-2022-silver", "com.apple.macbookair-13-2022-silver.icns")]
        } else if value.contains("macbook pro") || value.contains("macbookpro") || value.contains("mbp") {
            candidates = [("com.apple.macbookpro-14-2021-silver", "com.apple.macbookpro-14-2021-silver.icns")]
        } else if value.contains("macbook") || value.contains("mb ") {
            candidates = [("com.apple.macbook-retina-silver", "com.apple.macbook-retina-silver.icns")]
        } else if value.contains("mac mini") || value.contains("macmini") || tokens.contains("mini") {
            if tokens.contains("2018") || value.contains("macmini8") {
                candidates = [
                    ("com.apple.macmini-2018", "com.apple.macmini-2018.icns"),
                    ("com.apple.macmini-2020", "com.apple.macmini-2020.icns"),
                ]
            } else if isLegacyPreM4MacMini(value: value, tokens: tokens) {
                candidates = [("com.apple.macmini-2020", "com.apple.macmini-2020.icns")]
            } else {
                // M4+ (2024 redesigned compact chassis) lives in CoreTypes-0021.bundle; fall back cleanly on macOS 14.
                candidates = [
                    ("com.apple.macmini-2024", nil),
                    ("com.apple.macmini-2020", "com.apple.macmini-2020.icns"),
                ]
            }
        } else if value.contains("mac studio") || value.contains("macstudio") {
            candidates = [("com.apple.macstudio", "com.apple.macstudio.icns")]
        } else if value.contains("imac pro") || value.contains("imacpro") {
            candidates = [("com.apple.imacpro-2017", "com.apple.imacpro-2017.icns")]
        } else if value.contains("imac") {
            candidates = [("com.apple.imac-2021-silver", "com.apple.imac-2021-silver.icns")]
        } else if value.contains("mac pro") || value.contains("macpro") {
            candidates = [("com.apple.macpro-2019", "com.apple.macpro-2019.icns")]
        } else {
            if isWindowsPC(value: value, tokens: tokens),
               let bundled = bundledDeviceIconURL(named: "windows-pc") {
                return bundled
            }
            candidates = []
        }

        for candidate in candidates {
            if let url = SystemDeviceIconCatalog.shared.iconURL(forUTType: candidate.utType) {
                return url
            }
            if let fileName = candidate.fallbackFile {
                let url = coreTypesResources.appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
        }
        return nil
    }

    private static func isWindowsPC(value: String, tokens: Set<String>) -> Bool {
        if value.contains("windows") || value.contains("desktop") || value.contains("台式") ||
            value.contains("thinkpad") || value.contains("surface") || value.contains("win10") ||
            value.contains("win11") {
            return true
        }
        return !tokens.isDisjoint(with: ["pc", "win", "windows", "desktop", "workstation", "laptop"])
    }

    private static func bundledDeviceIconURL(named name: String) -> URL? {
        let candidates: [URL?] = [
            Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Resources/Devices"),
            Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Devices"),
            Bundle.module.resourceURL?.appendingPathComponent("Resources/Devices/\(name).png"),
            Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Devices"),
            Bundle.main.url(forResource: name, withExtension: "png"),
        ]
        for url in candidates.compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    private static func isLegacyPreM4MacMini(value: String, tokens: Set<String>) -> Bool {
        if !tokens.isDisjoint(with: ["m1", "m2", "2020", "2023", "intel"]) {
            return true
        }
        return value.contains("macmini9") || value.contains("mac14,3") || value.contains("mac14,12")
    }

    private static func asciiTokens(_ value: String) -> Set<String> {
        var result = Set<String>()
        var current = ""
        for scalar in value.unicodeScalars {
            if scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar)) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                result.insert(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            result.insert(current)
        }
        return result
    }

    private static func normalized(_ value: String) -> String {
        value
            .lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
    }
}

private struct SystemDeviceIconCatalog: Sendable {
    static let shared = SystemDeviceIconCatalog()

    private static let coreTypes = URL(filePath: "/System/Library/CoreServices/CoreTypes.bundle/Contents")
    private let exact: [String: URL]
    private let colorFallback: [String: URL]
    private let byUTType: [String: URL]

    init() {
        let declarations = Self.loadDeclarations()
        var exact: [String: URL] = [:]
        var colorFallback: [String: URL] = [:]
        var byUTType: [String: URL] = [:]
        for declaration in declarations.values {
            var visited = Set<String>()
            guard let icon = Self.resolveIcon(for: declaration.identifier, declarations: declarations, visited: &visited) else { continue }
            byUTType[declaration.identifier.lowercased()] = icon
            for modelCode in declaration.modelCodes {
                let normalized = modelCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let base = Self.baseModel(for: normalized) {
                    colorFallback[base] = colorFallback[base] ?? icon
                } else {
                    exact[normalized] = icon
                }
            }
        }
        self.exact = exact
        self.colorFallback = colorFallback
        self.byUTType = byUTType
    }

    func iconURL(for modelIdentifier: String) -> URL? {
        let normalized = modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let url = exact[normalized] { return url }
        if let base = Self.baseModel(for: normalized), let url = colorFallback[base] { return url }
        return colorFallback[normalized]
    }

    func iconURL(forUTType identifier: String) -> URL? {
        byUTType[identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    private static func loadDeclarations() -> [String: DeviceIconDeclaration] {
        var result: [String: DeviceIconDeclaration] = [:]
        for plistURL in infoPlistURLs() {
            guard let plist = NSDictionary(contentsOf: plistURL) as? [String: Any] else { continue }
            let resources = plistURL.deletingLastPathComponent().lastPathComponent == "Contents"
                ? plistURL.deletingLastPathComponent().appendingPathComponent("Resources")
                : plistURL.deletingLastPathComponent()
            for key in ["UTExportedTypeDeclarations", "UTImportedTypeDeclarations"] {
                guard let items = plist[key] as? [[String: Any]] else { continue }
                for item in items {
                    guard let identifier = item["UTTypeIdentifier"] as? String else { continue }
                    let declaration = DeviceIconDeclaration(
                        identifier: identifier,
                        parents: strings(item["UTTypeConformsTo"]),
                        iconFileName: (item["UTTypeIcons"] as? [String: Any])?["UTTypeIconFile"] as? String,
                        modelCodes: strings((item["UTTypeTagSpecification"] as? [String: Any])?["com.apple.device-model-code"]),
                        resources: resources
                    )
                    result[identifier] = declaration.merging(result[identifier])
                }
            }
        }
        return result
    }

    private static func infoPlistURLs() -> [URL] {
        var urls = [coreTypes.appendingPathComponent("Info.plist")]
        let library = coreTypes.appendingPathComponent("Library")
        guard let enumerator = FileManager.default.enumerator(
            at: library,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return urls }
        for case let url as URL in enumerator where url.lastPathComponent == "Info.plist" {
            urls.append(url)
        }
        return urls
    }

    private static func resolveIcon(for identifier: String, declarations: [String: DeviceIconDeclaration], visited: inout Set<String>) -> URL? {
        guard visited.insert(identifier).inserted, let declaration = declarations[identifier] else { return nil }
        if let fileName = declaration.iconFileName, let url = existingIcon(fileName, resources: declaration.resources) { return url }
        for parent in declaration.parents {
            if let url = resolveIcon(for: parent, declarations: declarations, visited: &visited) { return url }
        }
        return nil
    }

    private static func existingIcon(_ fileName: String, resources: URL) -> URL? {
        let candidates = fileName.hasSuffix(".icns") ? [fileName] : [fileName, "\(fileName).icns"]
        for root in [resources, coreTypes.appendingPathComponent("Resources")] {
            for candidate in candidates {
                let url = root.appendingPathComponent(candidate)
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
        }
        return nil
    }

    private static func strings(_ value: Any?) -> [String] {
        if let string = value as? String { return [string] }
        return (value as? [String]) ?? []
    }

    private static func baseModel(for value: String) -> String? {
        guard let range = value.range(of: "@ecolor=") else { return nil }
        return String(value[..<range.lowerBound])
    }
}

private struct DeviceIconDeclaration {
    let identifier: String
    let parents: [String]
    let iconFileName: String?
    let modelCodes: [String]
    let resources: URL

    func merging(_ other: DeviceIconDeclaration?) -> DeviceIconDeclaration {
        guard let other else { return self }
        return DeviceIconDeclaration(
            identifier: identifier,
            parents: parents.isEmpty ? other.parents : parents,
            iconFileName: iconFileName ?? other.iconFileName,
            modelCodes: Array(Set(modelCodes + other.modelCodes)),
            resources: iconFileName == nil && other.iconFileName != nil ? other.resources : resources
        )
    }
}
