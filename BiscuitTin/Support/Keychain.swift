import Foundation
import Security

/// Minimal Keychain wrapper for the Immich access token (DESIGN.md D7, §15).
///
/// Items use `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so background upload sync (M6)
/// can still authenticate while the device is locked, and the token never leaves this device in
/// a backup: a restored phone signs in again. The password itself is never stored — only the
/// token the server issues in exchange for it.
enum Keychain {
    private static let service = Log.subsystem
    private static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    static func set(_ value: String, for account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = accessibility

        var status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let attributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: accessibility
            ]
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        }
        if status != errSecSuccess {
            Log.immich.error("Keychain write failed for \(account, privacy: .public): \(status)")
        }
    }

    /// Applies the current accessibility to an item an earlier version stored.
    static func tighten(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        guard let current = self.accessibility(of: account), current != accessibility as String else { return }
        let status = SecItemUpdate(query as CFDictionary,
                                   [kSecAttrAccessible as String: accessibility] as CFDictionary)
        if status != errSecSuccess {
            Log.immich.error("Couldn't tighten a Keychain item: \(status, privacy: .public)")
        }
    }

    static func accessibility(of account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return (item as? [String: Any])?[kSecAttrAccessible as String] as? String
    }

    static func get(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func remove(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
