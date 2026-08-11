import Foundation
import Security

/// Thin wrapper over the Keychain's generic-password items — the storage
/// primitive behind both saved passwords (`ConnectionStore`) and SSH
/// private keys (`KeyStore`). Each item is addressed by (service,
/// account); values are raw `Data`.
///
/// Centralizing this keeps the security-sensitive attributes in one place:
/// every item is stored `WhenUnlockedThisDeviceOnly` — device-local (no
/// iCloud sync), readable only while the device is unlocked. Scattering the
/// `SecItem*` dictionaries risks one write path silently omitting that
/// accessibility class.
enum Keychain {
    /// Read one item's data, or nil if absent.
    static func read(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return data
    }

    /// Read every item under a service as (account, data) pairs.
    static func readAll(service: String) -> [(account: String, data: Data)] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]]
        else { return [] }
        return items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data
            else { return nil }
            return (account, data)
        }
    }

    /// Upsert one item. Implemented as delete-then-add so the value and
    /// accessibility class are always freshly set. Returns the add's
    /// `OSStatus` for callers that must surface failures (`errSecSuccess`
    /// on success).
    @discardableResult
    static func write(service: String, account: String, data: Data) -> OSStatus {
        delete(service: service, account: account)
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data,
        ]
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    static func delete(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
