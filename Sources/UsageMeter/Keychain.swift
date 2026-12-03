import Foundation
import Security

enum Keychain {
    /// 僅讀 generic password 的屬性（`kSecAttrModificationDate`），不讀密碼本文（不會觸發權限詢問）。
    static func genericPasswordModificationDate(service: String, account: String) -> (Date?, OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let attrs = item as? [String: Any] else {
            return (nil, status)
        }
        let date = (attrs[kSecAttrModificationDate as String] as? Date)
            ?? (attrs[kSecAttrCreationDate as String] as? Date)
        return (date, status)
    }

    /// 讀取 generic password 的原始資料並回傳 OSStatus（呼叫端可區分 errSecItemNotFound 與拒絕存取）。
    /// 注意:讀取屬於其他 app 的條目(如 "Claude Safe Storage")時,macOS 會跳權限詢問。
    static func genericPasswordWithStatus(service: String, account: String) -> (Data?, OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return (nil, status)
        }
        return (data, status)
    }

    /// 讀取 generic password 的原始資料(找不到回 nil)。
    /// 注意:讀取屬於其他 app 的條目(如 "Claude Safe Storage")時,macOS 會跳權限詢問。
    static func genericPassword(service: String, account: String) -> Data? {
        genericPasswordWithStatus(service: service, account: account).0
    }

    static func setGenericPassword(_ data: Data, service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        var add = query
        attrs.forEach { add[$0.key] = $0.value }
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
            guard updateStatus == errSecSuccess else { throw KeychainError.unexpectedStatus(updateStatus) }
            return
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    static func deleteGenericPassword(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status): return "Keychain status \(status)"
        }
    }
}
