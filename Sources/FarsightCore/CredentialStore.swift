// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(Security)
import Security
#endif

/// Stores passwords and SSH keys in the system Keychain — never in the library file.
///
/// Each password is stored with a *binding*: a digest of where it may be sent (see
/// `SavedScreen.passwordBinding`). A lookup with a different binding returns nil, so editing
/// the library file to point a saved computer at another host makes Farsight ask for the
/// password again instead of sending it there.
public protocol CredentialStore: Sendable {
    func password(for screenID: UUID, binding: String) -> String?
    func setPassword(_ password: String?, for screenID: UUID, binding: String) throws
    /// Password for the computer's SSH tunnel (when it uses password authentication).
    func sshPassword(for screenID: UUID, binding: String) -> String?
    func setSSHPassword(_ password: String?, for screenID: UUID, binding: String) throws
    func sshKey(named name: String) -> Data?
    func setSSHKey(_ key: Data?, named name: String) throws
    func sshKeyNames() -> [String]
    /// Whether a password or SSH password is saved for the computer, checked without reading
    /// the secret itself (so it never triggers a Keychain prompt).
    func hasSavedPassword(for screenID: UUID) -> Bool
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
        readItem(account, kind: kind)?.data
    }

    private func readItem(_ account: String, kind: Kind) -> (data: Data, binding: String?)? {
        var q = query(account, kind: kind)
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let item = out as? [String: Any], let data = item[kSecValueData as String] as? Data else { return nil }
        let binding = (item[kSecAttrGeneric as String] as? Data).map { String(decoding: $0, as: UTF8.self) }
        return (data, binding)
    }

    /// Returns the secret only when it was stored for the same destination. Items saved before
    /// bindings existed are adopted once with the current binding.
    private func readBound(_ account: String, kind: Kind, binding: String) -> String? {
        guard let item = readItem(account, kind: kind) else { return nil }
        let secret = String(decoding: item.data, as: UTF8.self)
        guard let stored = item.binding else {
            try? write(item.data, account, kind: kind, binding: binding)
            return secret
        }
        return stored == binding ? secret : nil
    }

    private func write(_ data: Data?, _ account: String, kind: Kind, binding: String? = nil) throws {
        SecItemDelete(query(account, kind: kind) as CFDictionary)
        guard let data else { return }
        let isKey = kind == .sshKey
        var add: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: "\(service).\(kind.rawValue)",
                                  kSecAttrAccount as String: account,
                                  kSecValueData as String: data]
        if let binding { add[kSecAttrGeneric as String] = Data(binding.utf8) }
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

    public func password(for screenID: UUID, binding: String) -> String? {
        readBound(screenID.uuidString, kind: .password, binding: binding)
    }

    public func setPassword(_ password: String?, for screenID: UUID, binding: String) throws {
        try write(password.map { Data($0.utf8) }, screenID.uuidString, kind: .password, binding: binding)
    }

    public func sshPassword(for screenID: UUID, binding: String) -> String? {
        readBound(screenID.uuidString, kind: .sshPassword, binding: binding)
    }

    public func setSSHPassword(_ password: String?, for screenID: UUID, binding: String) throws {
        try write(password.map { Data($0.utf8) }, screenID.uuidString, kind: .sshPassword, binding: binding)
    }

    public func sshKey(named name: String) -> Data? { read(name, kind: .sshKey) }
    public func setSSHKey(_ key: Data?, named name: String) throws { try write(key, name, kind: .sshKey) }

    public func hasSavedPassword(for screenID: UUID) -> Bool {
        [Kind.password, .sshPassword].contains { kind in
            var q = query(screenID.uuidString, kind: kind)
            q[kSecReturnAttributes as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: AnyObject?
            return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
        }
    }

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
    private var passwords: [UUID: (String, String)] = [:]
    private var sshPasswords: [UUID: (String, String)] = [:]
    private var keys: [String: Data] = [:]
    public init() {}
    public func password(for id: UUID, binding: String) -> String? {
        lock.withLock { passwords[id].flatMap { $0.1 == binding ? $0.0 : nil } }
    }
    public func setPassword(_ p: String?, for id: UUID, binding: String) throws {
        lock.withLock { passwords[id] = p.map { ($0, binding) } }
    }
    public func sshPassword(for id: UUID, binding: String) -> String? {
        lock.withLock { sshPasswords[id].flatMap { $0.1 == binding ? $0.0 : nil } }
    }
    public func setSSHPassword(_ p: String?, for id: UUID, binding: String) throws {
        lock.withLock { sshPasswords[id] = p.map { ($0, binding) } }
    }
    public func sshKey(named n: String) -> Data? { lock.withLock { keys[n] } }
    public func setSSHKey(_ k: Data?, named n: String) throws { lock.withLock { keys[n] = k } }
    public func sshKeyNames() -> [String] { lock.withLock { keys.keys.sorted() } }
    public func hasSavedPassword(for id: UUID) -> Bool {
        lock.withLock { passwords[id] != nil || sshPasswords[id] != nil }
    }
}
