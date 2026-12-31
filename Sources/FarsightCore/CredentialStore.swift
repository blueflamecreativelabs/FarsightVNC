// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(Security)
import Security
#endif

/// Stores passwords and SSH keys in the system Keychain — never in the library file.
public protocol CredentialStore: Sendable {
    func password(for screenID: UUID) -> String?
    func setPassword(_ password: String?, for screenID: UUID) throws
    func sshKey(named name: String) -> Data?
    func setSSHKey(_ key: Data?, named name: String) throws
    func sshKeyNames() -> [String]
}

public enum CredentialError: Error, LocalizedError {
    case keychain(Int32)
    public var errorDescription: String? {
        switch self { case .keychain(let s): return "Keychain error \(s)" }
    }
}

#if canImport(Security)
public struct KeychainCredentialStore: CredentialStore {
    public let service: String
    /// Sync through iCloud Keychain.
    public let synchronizable: Bool

    public init(service: String = "org.farsightvnc", synchronizable: Bool = true) {
        self.service = service
        self.synchronizable = synchronizable
    }

    private func base(_ account: String, kind: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "\(service).\(kind)",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!]
    }

    private func read(_ account: String, kind: String) -> Data? {
        var q = base(account, kind: kind)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    private func write(_ data: Data?, _ account: String, kind: String) throws {
        let q = base(account, kind: kind)
        SecItemDelete(q as CFDictionary)
        guard let data else { return }
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
    }

    public func password(for screenID: UUID) -> String? {
        read(screenID.uuidString, kind: "password").map { String(decoding: $0, as: UTF8.self) }
    }

    public func setPassword(_ password: String?, for screenID: UUID) throws {
        try write(password.map { Data($0.utf8) }, screenID.uuidString, kind: "password")
    }

    public func sshKey(named name: String) -> Data? { read(name, kind: "sshkey") }
    public func setSSHKey(_ key: Data?, named name: String) throws { try write(key, name, kind: "sshkey") }

    public func sshKeyNames() -> [String] {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "\(service).sshkey",
                                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
                                kSecReturnAttributes as String: true,
                                kSecMatchLimit as String: kSecMatchLimitAll]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }
}
#endif

/// In-memory store for tests and previews.
public final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [UUID: String] = [:]
    private var keys: [String: Data] = [:]
    public init() {}
    public func password(for id: UUID) -> String? { lock.withLock { passwords[id] } }
    public func setPassword(_ p: String?, for id: UUID) throws { lock.withLock { passwords[id] = p } }
    public func sshKey(named n: String) -> Data? { lock.withLock { keys[n] } }
    public func setSSHKey(_ k: Data?, named n: String) throws { lock.withLock { keys[n] = k } }
    public func sshKeyNames() -> [String] { lock.withLock { keys.keys.sorted() } }
}
