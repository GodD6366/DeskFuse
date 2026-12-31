import Foundation
import Security

/// The only item shared with the extension is a short-lived, explicitly selected HTTP destination.
/// Pairing keys, clipboard entries and transfer payloads stay in their respective sandboxes.
enum SharedDestination {
    private struct Grant: Codable {
        let desktop: String
        let address: String
        let name: String
        let credential: String
        let issued: Date

        var expires: Date { issued.addingTimeInterval(120) }

        var session: QuickShare? {
            let authority = address.split(separator: ":", omittingEmptySubsequences: false)
            guard authority.count == 2, MobileLink.isPrivate(String(authority[0])),
                  let port = UInt16(authority[1]), port > 0, String(port) == authority[1],
                  let platform = MobileLink.Desktop(rawValue: desktop) else { return nil }
            switch platform {
            case .mac:
                let prefix = "DeskFuseLanWebSession="
                guard credential.hasPrefix(prefix) else { return nil }
                let parts = credential.dropFirst(prefix.count).split(separator: ".")
                guard parts.count == 2, parts[0].utf8.count == 24, parts[1].utf8.count == 44,
                      Data(base64Encoded: String(parts[0]))?.count == 16,
                      Data(base64Encoded: String(parts[1]))?.count == 32 else { return nil }
            case .windows:
                guard credential.count == 48, credential.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            }
            return QuickShare(desktop: platform, address: address, name: name, lists: [], credential: credential)
        }
    }

    private static var query: [String: Any]? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "DeskFuseShareGroup") as? String,
              group.hasSuffix(".quickshare"), !group.contains("$") else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: group,
            kSecAttrService as String: "DeskFuse.QuickShare",
            kSecAttrAccount as String: "destination",
        ]
    }

    static func enable(_ session: QuickShare) -> Date? {
        let grant = Grant(desktop: session.desktop.rawValue, address: session.address,
                          name: String(session.name.prefix(96)), credential: session.credential, issued: Date())
        guard var attributes = query, grant.session != nil, let data = try? JSONEncoder().encode(grant) else { return nil }
        clear()
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecValueData as String] = data
        guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { return nil }
        return grant.expires
    }

    static func load() -> QuickShare? {
        guard var attributes = query else { return nil }
        attributes[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(attributes as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let grant = try? JSONDecoder().decode(Grant.self, from: data) else { return nil }
        let now = Date()
        guard grant.issued <= now, now < grant.expires else {
            clear()
            return nil
        }
        return grant.session
    }

    static func clear() {
        guard let query else { return }
        SecItemDelete(query as CFDictionary)
    }
}
