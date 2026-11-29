import Foundation
import Security

struct SyncSettings: Codable, Equatable {
    enum Transport: String, Codable, CaseIterable, Identifiable {
        case none, github
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: return "なし（この端末だけ）"
            case .github: return "GitHub"
            }
        }
    }

    var transport: Transport = .none
    var owner = ""
    var repo = ""
    var branch = "main"
    /// Folder in the repository that holds the logs.
    var directory = "log"
    var deviceName = "iphone"
    var encryption = false

    private static let key = "syncSettings"

    static func load() -> SyncSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(SyncSettings.self, from: data) else { return SyncSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    /// Changing any of these means talking to a different place.
    func sameDestination(as other: SyncSettings) -> Bool {
        transport == other.transport && owner == other.owner && repo == other.repo
            && branch == other.branch && directory == other.directory
    }
}

/// Small wrapper around the keychain for secrets (GitHub token, encryption key).
enum Keychain {
    static let service = "OrgTaskSync"

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String?, for account: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }
}
