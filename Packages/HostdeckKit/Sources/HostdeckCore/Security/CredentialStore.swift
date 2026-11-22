import Foundation
import Security
import Synchronization

public enum SecretKind: String, Sendable {
    case password, passphrase
}

/// Identifies a secret. Includes the server identity so a secret saved for
/// `u@a:22` can never be returned for `u@b:22`.
public struct CredentialKey: Hashable, Sendable {
    public var serverID: UUID
    public var kind: SecretKind
    public var identity: String

    public init(serverID: UUID, kind: SecretKind, identity: String) {
        self.serverID = serverID
        self.kind = kind
        self.identity = identity
    }

    /// `<kind>:<uuid>:<identity>`
    public var account: String { "\(kind.rawValue):\(serverID.uuidString):\(identity)" }
}

public protocol CredentialStore: Sendable {
    func secret(_ key: CredentialKey) throws -> String?
    func setSecret(_ s: String, for key: CredentialKey) throws
    func deleteAll(serverID: UUID) throws
}

/// Account-level access to a secret store, used to copy secrets between stores.
public protocol RawSecretStore: Sendable {
    func accounts() throws -> [String]
    func secret(account: String) throws -> String?
    func setSecret(_ s: String, account: String) throws
}

/// Never carries secret material, only the Security status code.
public struct CredentialStoreError: Error, Equatable, CustomStringConvertible, Sendable {
    public let status: Int32
    public var description: String {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "unknown"
        return "Keychain error \(status): \(text)"
    }
}

public final class KeychainCredentialStore: CredentialStore, RawSecretStore {
    private let service: String

    public init(service: String = StorageNames.keychainService) {
        self.service = service
    }

    private func baseQuery(account: String? = nil) -> [CFString: Any] {
        var q: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
        ]
        if let account { q[kSecAttrAccount] = account }
        return q
    }

    public func secret(_ key: CredentialKey) throws -> String? {
        try secret(account: key.account)
    }

    public func setSecret(_ s: String, for key: CredentialKey) throws {
        try setSecret(s, account: key.account)
    }

    public func accounts() throws -> [String] {
        var q = baseQuery()
        q[kSecReturnAttributes] = true
        q[kSecMatchLimit] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw CredentialStoreError(status: status) }
        return ((out as? [[String: Any]]) ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
    }

    public func secret(account: String) throws -> String? {
        var q = baseQuery(account: account)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialStoreError(status: status) }
        guard let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setSecret(_ s: String, account: String) throws {
        let data = Data(s.utf8)
        let status = SecItemUpdate(
            baseQuery(account: account) as CFDictionary,
            [kSecValueData: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw CredentialStoreError(status: status) }
        var add = baseQuery(account: account)
        add[kSecValueData] = data
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw CredentialStoreError(status: addStatus) }
    }

    public func deleteAll(serverID: UUID) throws {
        var q = baseQuery()
        q[kSecReturnAttributes] = true
        q[kSecMatchLimit] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return }
        guard status == errSecSuccess else { throw CredentialStoreError(status: status) }
        let marker = ":\(serverID.uuidString):"
        for item in (out as? [[String: Any]]) ?? [] {
            guard let account = item[kSecAttrAccount as String] as? String, account.contains(marker) else { continue }
            let del = SecItemDelete(baseQuery(account: account) as CFDictionary)
            guard del == errSecSuccess || del == errSecItemNotFound else {
                throw CredentialStoreError(status: del)
            }
        }
    }
}

public final class InMemoryCredentialStore: CredentialStore, RawSecretStore {
    private let items = Mutex<[String: String]>([:])

    public init() {}

    public func secret(_ key: CredentialKey) throws -> String? {
        items.withLock { $0[key.account] }
    }

    public func setSecret(_ s: String, for key: CredentialKey) throws {
        items.withLock { $0[key.account] = s }
    }

    public func accounts() throws -> [String] {
        items.withLock { Array($0.keys) }
    }

    public func secret(account: String) throws -> String? {
        items.withLock { $0[account] }
    }

    public func setSecret(_ s: String, account: String) throws {
        items.withLock { $0[account] = s }
    }

    public func deleteAll(serverID: UUID) throws {
        let marker = ":\(serverID.uuidString):"
        items.withLock { dict in
            for account in dict.keys where account.contains(marker) { dict[account] = nil }
        }
    }
}
