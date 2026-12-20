import Foundation
import Security

/// The sync token, in the Keychain, one per server.
enum TokenStore {
    private static func query(_ server: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.marcfeldman.moneymotion.sync",
            kSecAttrAccount: server,
        ]
    }

    static func token(for server: String) -> String? {
        var query = query(server)
        query[kSecReturnData] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String, for server: String) throws {
        delete(for: server)
        var item = query(server)
        item[kSecValueData] = Data(token.utf8)
        // this phone only, and readable once it has been unlocked after a restart
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw SyncError.refused("Couldn't save the sign-in (Keychain error \(status)).") }
    }

    static func delete(for server: String) {
        SecItemDelete(query(server) as CFDictionary)
    }
}
