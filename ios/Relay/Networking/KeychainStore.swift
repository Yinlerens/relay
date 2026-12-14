import Foundation
import Security

enum KeychainError: LocalizedError, Sendable, Equatable {
    case osStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .osStatus(let status):
            return "钥匙串写入失败（状态码 \(status)）"
        }
    }
}

/// Minimal Keychain wrapper (Security.framework) for server URLs, bearer tokens, and game credentials.
enum KeychainStore {
    private static let service = "com.makima.relay"

    enum Key: String {
        case serverURL
        case bearerToken
        case localServerURL
        case localBearerToken
        case kuroSession
        case kuroDeviceId
        case zzzSession
        case zzzDeviceId
        case zzzDeviceFp
    }

    static func string(for key: Key) -> String? {
        var query = baseQuery(for: key)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Saves or deletes a value in Keychain and throws a structured `KeychainError` on failure.
    static func save(_ value: String?, for key: Key) throws {
        let status = writeStatus(value, for: key)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.osStatus(status)
        }
    }

    @discardableResult
    static func set(_ value: String?, for key: Key) -> Bool {
        let status = writeStatus(value, for: key)
        return status == errSecSuccess || (value?.isEmpty != false && status == errSecItemNotFound)
    }

    @discardableResult
    static func delete(_ key: Key) -> Bool {
        let status = SecItemDelete(baseQuery(for: key) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func writeStatus(_ value: String?, for key: Key) -> OSStatus {
        guard let value, !value.isEmpty else {
            return SecItemDelete(baseQuery(for: key) as CFDictionary)
        }
        let data = Data(value.utf8)
        let query = baseQuery(for: key)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return errSecSuccess }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            for (k, v) in attributes { addQuery[k] = v }
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return updateStatus
    }

    private static func baseQuery(for key: Key) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
        ]
    }
}
