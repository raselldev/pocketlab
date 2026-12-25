import Foundation
import Security

/// Thin wrapper over generic-password Keychain items, namespaced by service.
nonisolated struct KeychainStore: Sendable {
    let service: String

    init(service: String) {
        self.service = service
    }

    func get(_ account: String) -> Data? {
        var query = baseQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    func getString(_ account: String) -> String? {
        get(account).map { String(decoding: $0, as: UTF8.self) }
    }

    @discardableResult
    func set(_ data: Data, for account: String) -> Bool {
        let query = baseQuery(account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // Available while the device is unlocked; never migrates to other devices.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add.merge(attributes) { $1 }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    @discardableResult
    func setString(_ value: String, for account: String) -> Bool {
        set(Data(value.utf8), for: account)
    }

    @discardableResult
    func delete(_ account: String) -> Bool {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Accounts stored under this service.
    func accounts() -> [String] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        query[kSecUseDataProtectionKeychain as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    private func baseQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

/// Management API token: generated on first launch, stored in the Keychain.
nonisolated final class TokenStore: @unchecked Sendable {
    private let keychain: KeychainStore
    private let lock = NSLock()
    private var cached: String?
    private static let account = "management-token"

    init(keychain: KeychainStore = KeychainStore(service: "dev.pocketlab.server")) {
        self.keychain = keychain
    }

    var token: String {
        lock.withLock {
            if let cached { return cached }
            if let stored = keychain.getString(Self.account), !stored.isEmpty {
                cached = stored
                return stored
            }
            let fresh = Self.generate()
            keychain.setString(fresh, for: Self.account)
            cached = fresh
            return fresh
        }
    }

    @discardableResult
    func regenerate() -> String {
        lock.withLock {
            let fresh = Self.generate()
            keychain.setString(fresh, for: Self.account)
            cached = fresh
            return fresh
        }
    }

    /// Validates an `Authorization: Bearer <token>` header in constant time.
    func authorize(_ header: String?) -> Bool {
        guard let header, header.lowercased().hasPrefix("bearer ") else { return false }
        let presented = header.dropFirst("bearer ".count).trimmingCharacters(in: .whitespaces)
        return Self.constantTimeEquals(presented, token)
    }

    static func generate(bytes: Int = 32) -> String {
        var data = Data(count: bytes)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return "pk_" + data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff = UInt8(x.count == y.count ? 0 : 1)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0
            let r = i < y.count ? y[i] : 0
            diff |= l ^ r
        }
        return diff == 0
    }
}
