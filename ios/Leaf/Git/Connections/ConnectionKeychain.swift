import Foundation
import Security

/// Keychain 에 두는 연결 한 건: 연결 정보(비밀 아님) + 토큰(비밀) + 연결한 시각.
///
/// 연결 정보와 토큰을 **같은 Keychain 항목**에 둔다. 이유:
/// - 토큰을 iCloud 키체인(`kSecAttrSynchronizable`)으로 동기화하면 연결 목록도 같이 옮겨 가서
///   iPhone·iPad 가 한 번만 연결하면 된다. 목록을 따로(iCloud KVS 등) 두면 둘이 어긋날 수 있고 iCloud capability 가 필요하다.
/// - 한 기기에서 항목을 지우면 iCloud 키체인이 다른 기기에서도 지운다 → "한 곳에서 해제하면 모두 해제".
struct ConnectionRecord: Codable, Sendable, Equatable, Identifiable {
    var connection: GitConnection
    var tokens: GitTokenSet
    /// 연결한 시각 (unix 초). 목록 순서 = `connectionForURL` 5단계의 "첫 번째 후보" 순서.
    var connectedAt: Int64

    var id: String { connection.id }

    enum CodingKeys: String, CodingKey {
        case connection, tokens
        case connectedAt = "connected_at"
    }
}

/// 연결 저장소 백엔드. 테스트에서는 메모리 구현을 쓴다.
protocol ConnectionSecrets: Sendable {
    func loadAll() -> [ConnectionRecord]
    func load(id: String) -> ConnectionRecord?
    /// 같은 id 가 있으면 덮어쓴다. `synchronizable` 이면 iCloud 키체인으로 동기화한다.
    @discardableResult func save(_ record: ConnectionRecord, synchronizable: Bool) -> Bool
    func delete(id: String)
    /// 예전(호스트 단위 PAT, `GitKeychain`) 항목
    func loadLegacy() -> [(host: String, credentials: GitCredentials)]
    func deleteLegacy(host: String)
}

/// 실제 Keychain 구현.
/// 기본 access group(앱 ID)을 쓰므로 iCloud 키체인 동기화에 별도 entitlement 가 필요 없다.
struct KeychainConnectionSecrets: ConnectionSecrets {
    static let service = "com.donghwan.leaf.connection"

    private func base(_ id: String? = nil) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            // 동기화 항목과 이 기기 전용 항목을 모두 찾는다
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        if let id { q[kSecAttrAccount as String] = id }
        return q
    }

    func loadAll() -> [ConnectionRecord] {
        var q = base()
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        let records = items.compactMap { item -> ConnectionRecord? in
            guard let data = item[kSecValueData as String] as? Data else { return nil }
            return try? JSONDecoder().decode(ConnectionRecord.self, from: data)
        }
        // 동기화 항목과 로컬 항목이 잠깐 같이 있을 수 있다 (공유 설정을 바꾸는 중 등). 최신 것 하나만.
        var byID: [String: ConnectionRecord] = [:]
        for r in records where byID[r.id] == nil || (byID[r.id]!.connectedAt < r.connectedAt) { byID[r.id] = r }
        return Array(byID.values)
    }

    func load(id: String) -> ConnectionRecord? {
        var q = base(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(ConnectionRecord.self, from: data)
    }

    @discardableResult
    func save(_ record: ConnectionRecord, synchronizable: Bool) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        var exact = base(record.id)
        exact[kSecAttrSynchronizable as String] = synchronizable ? kCFBooleanTrue : kCFBooleanFalse
        let status = SecItemUpdate(exact as CFDictionary, [
            kSecValueData as String: data,
            kSecAttrLabel as String: "Leaf: \(record.id)",
        ] as CFDictionary)
        if status == errSecSuccess { return true }
        // 없거나 동기화 설정이 다른 항목만 있으면 지우고 새로 넣는다
        SecItemDelete(base(record.id) as CFDictionary)
        var item = exact
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "Leaf: \(record.id)"
        // 동기화 항목은 ThisDeviceOnly 를 쓸 수 없다
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    func delete(id: String) {
        SecItemDelete(base(id) as CFDictionary)
    }

    func loadLegacy() -> [(host: String, credentials: GitCredentials)] {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: GitKeychain.service,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let host = item[kSecAttrAccount as String] as? String,
                  let data = item[kSecValueData as String] as? Data,
                  let credentials = try? JSONDecoder().decode(GitCredentials.self, from: data) else { return nil }
            return (host, credentials)
        }
    }

    func deleteLegacy(host: String) {
        GitKeychain.delete(host: host)
    }
}

/// 테스트용 메모리 구현
final class MemoryConnectionSecrets: ConnectionSecrets, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: (record: ConnectionRecord, sync: Bool)] = [:]
    private var legacy: [String: GitCredentials] = [:]

    init(legacy: [String: GitCredentials] = [:]) { self.legacy = legacy }

    func loadAll() -> [ConnectionRecord] { lock.withLock { records.values.map(\.record) } }
    func load(id: String) -> ConnectionRecord? { lock.withLock { records[id]?.record } }
    func isSynchronizable(id: String) -> Bool? { lock.withLock { records[id]?.sync } }

    @discardableResult
    func save(_ record: ConnectionRecord, synchronizable: Bool) -> Bool {
        lock.withLock { records[record.id] = (record, synchronizable) }
        return true
    }

    func delete(id: String) { lock.withLock { _ = records.removeValue(forKey: id) } }
    func loadLegacy() -> [(host: String, credentials: GitCredentials)] { lock.withLock { legacy.map { ($0.key, $0.value) } } }
    func deleteLegacy(host: String) { lock.withLock { _ = legacy.removeValue(forKey: host) } }
}
