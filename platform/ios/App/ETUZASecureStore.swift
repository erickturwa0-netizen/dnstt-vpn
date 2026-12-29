import Foundation
import Security

enum ETUZASecureStore {
    private static let service = "com.etuza.tunnelplus.server-sync"

    private static var sharedAccessGroup: String? {
        guard
            let group = Bundle.main.object(forInfoDictionaryKey: "ETUZASharedKeychainAccessGroup") as? String,
            !group.isEmpty,
            !group.contains("$(")
        else {
            return nil
        }
        return group
    }

    private static func query(for account: String) -> [String: Any]? {
        guard let accessGroup = sharedAccessGroup else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrAccount as String: account
        ]
    }

    static func read(_ account: String) -> Data? {
        guard var query = query(for: account) else { return nil }
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else {
            return nil
        }
        return result as? Data
    }

    static func write(_ data: Data, account: String) throws {
        guard let query = query(for: account) else {
            throw NSError(
                domain: "ETUZASecureStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The shared ETUZA Keychain access group is missing from this app build."]
            )
        }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var newItem = query
            attributes.forEach { newItem[$0.key] = $0.value }
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
            }
        } else if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func delete(_ account: String) throws {
        guard let query = query(for: account) else {
            throw NSError(
                domain: "ETUZASecureStore",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The shared ETUZA Keychain access group is missing from this app build."]
            )
        }
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func readString(_ account: String) -> String? {
        guard let data = read(account) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func writeString(_ value: String, account: String) throws {
        try write(Data(value.utf8), account: account)
    }
}
