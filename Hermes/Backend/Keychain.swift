import Foundation
import Security

/// The smallest honest Keychain store: string values under
/// this app's own service, readable only on this device
/// after the first unlock. Hermex (MIT) uses the
/// KeychainAccess package for the same job; the surface
/// needed here is small enough to stay dependency-free.
enum Keychain {
    private static var service: String {
        Bundle.main.bundleIdentifier ?? "app.coco.hermes"
    }

    static func string(forKey key: String) -> String? {
        try? checkedString(forKey: key)
    }

    /// Destructive identity changes must distinguish missing from inaccessible.
    static func checkedString(forKey key: String) throws -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadUnknown)
        }
        return value
    }

    @discardableResult
    static func set(_ value: String?, forKey key: String) -> Bool {
        guard let value else {
            let status = SecItemDelete(baseQuery(key) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(value.utf8)
        // Updating also moves an item written by an older build to the
        // current accessibility class; a value-only update kept the old one.
        let status = SecItemUpdate(baseQuery(key) as CFDictionary,
                                   [kSecValueData as String: data,
                                    kSecAttrAccessible as String: accessibility] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = baseQuery(key)
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = accessibility
            return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    /// Background reconnection needs the item after the first unlock; it is
    /// never synchronized or restored to another device.
    static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String

    enum AccessibilityMigration: Equatable {
        case absent, current, migrated, deferred, failed(OSStatus)
    }

    /// The stored accessibility class, without reading the secret itself.
    static func accessibilityClass(forKey key: String) throws -> String? {
        var query = baseQuery(key)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let attributes = item as? [String: Any] else {
            throw CocoaError(.fileReadUnknown)
        }
        return attributes[kSecAttrAccessible as String] as? String
    }

    /// Moves an existing item to the current class without rewriting its
    /// value. While the device is locked the change is deferred, never forced.
    @discardableResult
    static func migrateAccessibility(forKey key: String) -> AccessibilityMigration {
        let current: String?
        do { current = try accessibilityClass(forKey: key) }
        catch { return .deferred }
        guard let current else { return .absent }
        guard current != accessibility else { return .current }
        let status = SecItemUpdate(baseQuery(key) as CFDictionary,
                                   [kSecAttrAccessible as String: accessibility] as CFDictionary)
        switch status {
        case errSecSuccess: return .migrated
        case errSecInteractionNotAllowed: return .deferred
        case errSecItemNotFound: return .absent
        default: return .failed(status)
        }
    }

    static func baseQuery(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }
}
