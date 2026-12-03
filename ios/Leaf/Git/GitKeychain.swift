import Foundation
import Security

/// 예전 방식: PAT를 호스트(github.com 등) 하나당 하나씩 Keychain에 저장했다.
/// 지금은 "연결"(ConnectionStore)로 옮겼다. 이 타입은 기존 사용자의 항목을 읽어 토큰 연결로 옮기는 데만 쓴다
/// (`ConnectionStore.migrateLegacy`). 새로 저장하지 않는다.
enum GitKeychain {
    static let service = "com.donghwan.leaf.git"

    static func load(host: String) -> GitCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: host,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(GitCredentials.self, from: data)
    }

    static func save(_ credentials: GitCredentials, host: String) {
        guard let data = try? JSONEncoder().encode(credentials) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: host,
        ]
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = base
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func delete(host: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: host,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
