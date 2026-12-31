import Foundation
import Testing
@testable import FarsightCore

/// The optional Touch ID lock: saved passwords are read only after the authorizer approves.
@MainActor @Suite struct SavedPasswordLockTests {
    /// Refusing keeps the saved password unread and falls back to the password prompt,
    /// before any network activity.
    @Test func refusalAsksForThePasswordInstead() async throws {
        let store = MemoryCredentialStore()
        let screen = SavedScreen(name: "Box", host: "127.0.0.1", port: 1)
        try store.setPassword("secret", for: screen.id, binding: screen.passwordBinding)
        let session = RemoteSession(target: .saved(screen), credentialStore: store)
        var asked = 0
        session.authorizeSavedPasswords = { _ in asked += 1; return false }
        await session.connect()
        #expect(asked == 1)
        guard case .needsCredentials = session.state else {
            Issue.record("Expected the password prompt, got \(session.state)"); return
        }
    }

    /// Nothing saved: nothing to unlock, so the authorizer isn't bothered.
    @Test func noSavedPasswordMeansNoPrompt() async {
        let screen = SavedScreen(name: "Box", host: "127.0.0.1", port: 1)
        let session = RemoteSession(target: .saved(screen), credentialStore: MemoryCredentialStore())
        var asked = 0
        session.authorizeSavedPasswords = { _ in asked += 1; return false }
        let task = Task { await session.connect() }
        try? await Task.sleep(for: .milliseconds(200))
        session.cancel()
        await task.value
        #expect(asked == 0)
    }

    /// A password typed at the prompt is used as-is, without asking to unlock saved ones.
    @Test func typedPasswordSkipsTheLock() async throws {
        let store = MemoryCredentialStore()
        let screen = SavedScreen(name: "Box", host: "127.0.0.1", port: 1)
        try store.setPassword("secret", for: screen.id, binding: screen.passwordBinding)
        let session = RemoteSession(target: .saved(screen), credentialStore: store)
        var asked = 0
        session.authorizeSavedPasswords = { _ in asked += 1; return false }
        let task = Task { await session.connect(password: "typed") }
        try? await Task.sleep(for: .milliseconds(200))
        session.cancel()
        await task.value
        #expect(asked == 0)
    }

    @Test func memoryStoreReportsSavedPasswords() throws {
        let store = MemoryCredentialStore()
        let id = UUID()
        #expect(!store.hasSavedPassword(for: id))
        try store.setSSHPassword("pw", for: id, binding: "b")
        #expect(store.hasSavedPassword(for: id))
    }
}
