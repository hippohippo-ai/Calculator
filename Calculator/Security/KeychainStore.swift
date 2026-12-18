import Foundation
import Security

enum KeychainStoreError: LocalizedError {
    case status(OSStatus)

    var errorDescription: String? {
        switch self {
        case .status(let status):
            let detail = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return "安全存储访问失败：\(detail)"
        }
    }
}

/// Thin wrapper around the data-protection keychain.
/// All vault secrets are stored as non-synchronizable, this-device-only items.
enum KeychainStore {
    private static let service = "com.discreetvault.calculator.vault"

    static func setData(_ data: Data, account: String) throws {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
        var attributes = baseQuery(account: account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        attributes[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainStoreError.status(status)
        }
    }

    static func data(for account: String) -> Data? {
        try? dataIfPresent(for: account)
    }

    /// Returns the stored data, `nil` when no item exists, and throws for any other
    /// Keychain failure so callers can distinguish a missing item from a transient error.
    static func dataIfPresent(for account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw KeychainStoreError.status(status)
        }
        return result as? Data
    }

    static func remove(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
