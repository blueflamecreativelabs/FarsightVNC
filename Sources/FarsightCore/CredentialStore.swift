// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(Security)
import Security
#endif

/// Stores passwords and SSH keys in the system Keychain — never in the library file.
public protocol CredentialStore: Sendable {
    func password(for screenID: UUID) -> String?
    func setPassword(_ password: String?, for screenID: UUID) throws
    /// Password for the computer's SSH tunnel (when it uses password authentication).
    func sshPassword(for screenID: UUID) -> String?
    func setSSHPassword(_ password: String?, for screenID: UUID) throws
    func sshKey(named name: String) -> Data?
    func setSSHKey(_ key: Data?, named name: String) throws
    func sshKeyNames() -> [String]
}

public enum CredentialError: Error, LocalizedError {
    case keychain(Int32)
    public var errorDescription: String? {
        switch self {
        case .keychain(let s):
            #if canImport(Security)
            let text = SecCopyErrorMessageString(s, nil) as String? ?? "error \(s)"
            return "The Keychain couldn't save this item (\(text))."
            #else
            return "Keychain error \(s)"
            #endif
        }
    }
}

#if canImport(Security)
public struct KeychainCredentialStore: CredentialStore {
    public let service: String
    /// Sync passwords through iCloud Keychain. Private SSH keys never sync.
    public let synchronizable: Bool

    public init(service: String = "org.farsightvnc", synchronizable: Bool = true) {
        self.service = service
        self.synchronizable = synchronizable
    }

    private enum Kind: String { case password, sshPassword = "sshpassword", sshKey = "sshkey" }

    /// Lookups match both synced and local items, so switching storage modes never orphans data.
    private func query(_ account: String?, kind: Kind) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: "\(service).\(kind.rawValue)",
                                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny]
        if let account { q[kSecAttrAccount as String] = account }
        return q
    }

    private func read(_ account: String, kind: Kind) -> Data? {
        var q = query(account, kind: kind)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    private func write(_ data: Data?, _ account: String, kind: Kind) throws {
        SecItemDelete(query(account, kind: kind) as CFDictionary)
        guard let data else { return }
        let isKey = kind == .sshKey
        var add: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: "\(service).\(kind.rawValue)",
                                  kSecAttrAccount as String: account,
                                  kSecValueData as String: data]
        // Private keys: this device only, and only while unlocked. Passwords may sync.
        let sync = synchronizable && !isKey
        add[kSecAttrSynchronizable as String] = sync
        add[kSecAttrAccessible as String] = sync ? kSecAttrAccessibleAfterFirstUnlock
            : (isKey ? kSecAttrAccessibleWhenUnlockedThisDeviceOnly : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        #if os(macOS)
        // The data-protection keychain needs a signed build with a keychain-access-group
        // entitlement; development builds fall back to the login keychain, unsynchronized.
        var modern = add
        modern[kSecUseDataProtectionKeychain as String] = true
        var status = SecItemAdd(modern as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            add[kSecAttrSynchronizable as String] = false
            if sync { add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        #else
        let status = SecItemAdd(add as CFDictionary, nil)
        #endif
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
    }

    public func password(for screenID: UUID) -> String? {
        read(screenID.uuidString, kind: .password).map { String(decoding: $0, as: UTF8.self) }
    }

    public func setPassword(_ password: String?, for screenID: UUID) throws {
        try write(password.map { Data($0.utf8) }, screenID.uuidString, kind: .password)
    }

    public func sshPassword(for screenID: UUID) -> String? {
        read(screenID.uuidString, kind: .sshPassword).map { String(decoding: $0, as: UTF8.self) }
    }

    public func setSSHPassword(_ password: String?, for screenID: UUID) throws {
        try write(password.map { Data($0.utf8) }, screenID.uuidString, kind: .sshPassword)
    }

    public func sshKey(named name: String) -> Data? { read(name, kind: .sshKey) }
    public func setSSHKey(_ key: Data?, named name: String) throws { try write(key, name, kind: .sshKey) }

    public func sshKeyNames() -> [String] {
        var q = query(nil, kind: .sshKey)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [] }
        return Array(Set(items.compactMap { $0[kSecAttrAccount as String] as? String })).sorted()
    }
}
#endif

/// In-memory store for tests and previews.
public final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [UUID: String] = [:]
    private var sshPasswords: [UUID: String] = [:]
    private var keys: [String: Data] = [:]
    public init() {}
    public func password(for id: UUID) -> String? { lock.withLock { passwords[id] } }
    public func setPassword(_ p: String?, for id: UUID) throws { lock.withLock { passwords[id] = p } }
    public func sshPassword(for id: UUID) -> String? { lock.withLock { sshPasswords[id] } }
    public func setSSHPassword(_ p: String?, for id: UUID) throws { lock.withLock { sshPasswords[id] = p } }
    public func sshKey(named n: String) -> Data? { lock.withLock { keys[n] } }
    public func setSSHKey(_ k: Data?, named n: String) throws { lock.withLock { keys[n] = k } }
    public func sshKeyNames() -> [String] { lock.withLock { keys.keys.sorted() } }
}
