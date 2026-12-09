import Foundation
import Security

/// The access tokens of HTTPS stores: one generic password item per host,
/// with the lowercased host (`StoreSettings.httpsHost`) as its account. A
/// token is read only for the host it was saved for, so a URL never gets
/// another host's token. It is never shown back.
enum Keychain {
    static let service = "dev.orgtasksync.app"

    private static func query(_ host: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: host,
        ]
    }

    /// The token saved for this host, if any.
    static func token(for host: String) -> String? {
        var q = query(host)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
            let data = out as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// A Keychain call failed with this status.
    struct Failure: Error {
        let status: OSStatus
    }

    /// Saves a token, not empty, for this host. The item is changed in place,
    /// so the old token stays if the new one cannot be written.
    static func setToken(_ token: String, for host: String) throws {
        let data = Data(token.utf8)
        var status = SecItemUpdate(query(host) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(host)
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
