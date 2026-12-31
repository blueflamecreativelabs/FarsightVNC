// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// The optional "Require Touch ID to use saved passwords" lock.
///
/// Farsight asks for Touch ID (Face ID, Optic ID, or the device password as a fallback) before
/// it reads a saved password from the Keychain. The check is made by Farsight, not enforced
/// by the Keychain item itself: it protects against someone using your unlocked computer to
/// connect, not against other software running as you.
@MainActor
enum SavedPasswordLock {
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: SettingsKey.requireBiometrics) }

    /// A recent approval covers sessions opened together (e.g. reopening several windows).
    private static let reuseWindow: TimeInterval = 60
    private static var lastApproval: Date?

    /// What the device offers, for labels: "Touch ID", "Face ID", "Optic ID", or nil if only
    /// the device password is available (or nothing at all).
    static var biometryName: String? {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return nil }
        switch context.biometryType {
        case .touchID: return "Touch ID"
        case .faceID: return "Face ID"
        case .opticID: return "Optic ID"
        default: return nil
        }
        #else
        return nil
        #endif
    }

    /// Whether the device can authenticate its owner at all (biometrics or password).
    static var isAvailable: Bool {
        #if canImport(LocalAuthentication)
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        #else
        false
        #endif
    }

    /// Approves reading saved passwords: always when the lock is off, otherwise after the user
    /// authenticates. `reason` completes "Farsight is trying to …".
    static func authorize(reason: String, allowReuse: Bool = true) async -> Bool {
        guard isEnabled || !allowReuse else { return true }
        if allowReuse, let last = lastApproval, Date().timeIntervalSince(last) < reuseWindow { return true }
        #if canImport(LocalAuthentication)
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            if ok { lastApproval = Date() }
            return ok
        } catch {
            return false
        }
        #else
        return false
        #endif
    }
}
