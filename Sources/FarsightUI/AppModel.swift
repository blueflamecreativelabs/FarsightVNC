// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import SwiftUI
import FarsightCore
import FarsightRFB

/// A link (farsight://, vnc://, ssh://) waiting for the user's go-ahead. Links come from
/// anywhere (web pages, chat), so Farsight never connects to an unsaved computer without asking.
public struct PendingLink: Identifiable, Equatable {
    public let id = UUID()
    public let url: ConnectionURL
    public let screen: SavedScreen
    /// The link names a computer already in the library (it connects with its saved settings).
    public var isSaved = false
    /// VNC sign-in from the link. In an ssh:// link the user and password belong to SSH.
    public var credentials: RFBCredentials {
        url.kind == .ssh ? RFBCredentials() : RFBCredentials(username: url.username, password: url.password)
    }
}

/// Something the user just removed, kept briefly so it can be undone.
public enum UndoableDeletion: Equatable {
    case computer(SavedScreen)
    case group(ScreenGroup, members: [UUID])
    case recents(Library.ClearedRecents)

    public var message: String {
        switch self {
        case .computer(let s): return "Deleted “\(s.name)”"
        case .group(let g, _): return "Deleted group “\(g.name)”"
        case .recents: return "Cleared recent connections"
        }
    }
}

/// App-wide state shared by every window.
@MainActor @Observable
public final class AppModel {
    public let library: Library
    public let credentials: CredentialStore
    public let nearby = NearbyBrowser()
    public private(set) var sessions: [UUID: RemoteSession] = [:]
    /// Storage the library is really using (iCloud falls back to local without the entitlement).
    public let effectiveStorage: LibraryStorage
    public let requestedStorage: LibraryStorage

    public var isShowingEditor = false
    public var editingScreen: SavedScreen?
    public var isShowingQuickConnect = false
    public var isShowingSetupGuide = false
    public var alertMessage: String?
    public var pendingLink: PendingLink?
    public private(set) var lastDeletion: UndoableDeletion?
    @ObservationIgnored private var deletionTask: Task<Void, Never>?

    public init(library: Library? = nil, credentials: CredentialStore? = nil) {
        let storage = LibraryStorage(rawValue: UserDefaults.standard.string(forKey: SettingsKey.storage) ?? "") ?? .local
        requestedStorage = storage
        if let library {
            self.library = library
            effectiveStorage = storage
        } else {
            let location = Library.location(storage: storage)
            effectiveStorage = location.storage
            self.library = Library(fileURL: location.url, watchForChanges: true)
        }
        #if canImport(Security)
        self.credentials = credentials ?? KeychainCredentialStore(synchronizable: effectiveStorage == .iCloud)
        #else
        self.credentials = credentials ?? MemoryCredentialStore()
        #endif
        #if os(macOS)
        SSHTunnel.reapStale()
        #endif
    }

    public var storageNotice: String? {
        requestedStorage == .iCloud && effectiveStorage == .local
            ? "iCloud Drive isn't available, so your library is stored on this device only." : nil
    }

    // MARK: Sessions

    /// Creates (but does not yet connect) a session; the session window/screen connects on appear.
    @discardableResult
    public func makeSession(_ target: ConnectionTarget, observe: Bool = false, credentials creds: RFBCredentials? = nil) -> RemoteSession {
        var target = target
        if case .address(let h, let p) = target {
            var s = target.screen
            s.cursorMode = defaultCursorMode
            target = .adHoc(SavedScreen(copying: s, host: h, port: p))
        }
        let session = RemoteSession(target: target, credentialStore: credentials, observe: observe, credentials: creds)
        session.authorizeSavedPasswords = { reason in await SavedPasswordLock.authorize(reason: reason) }
        sessions[session.id] = session
        switch target {
        case .saved(let s): library.markConnected(s.id)
        case .adHoc(let s):
            if s.ssh.enabled {
                library.addRecent(host: s.ssh.host.ifEmptyUse(s.host), port: s.ssh.port,
                                  username: s.ssh.username.isEmpty ? nil : s.ssh.username, viaSSH: true, vncPort: s.port)
            } else {
                library.addRecent(host: s.host, port: s.port, username: s.username.isEmpty ? nil : s.username)
            }
        default: break
        }
        return session
    }

    public func session(_ id: UUID) -> RemoteSession? { sessions[id] }

    public var hasActiveSessions: Bool { activeSessionCount > 0 }
    public var activeSessionCount: Int { sessions.values.filter(\.isConnected).count }

    /// After sleep or returning to the foreground, sessions whose socket died reconnect.
    public func checkAllConnections() {
        for s in sessions.values { s.checkConnection() }
    }

    /// Closes a session. The on-disconnect action (lock / log out) runs only when the user
    /// chose Disconnect, never because a window went away.
    public func close(_ id: UUID, runAction: Bool = false) async {
        guard let s = sessions[id] else { return }
        await s.disconnect(runAction: runAction)
        if case .saved(let screen) = s.target { library.markConnected(screen.id, display: s.selectedDisplay) }
        sessions[id] = nil
    }

    /// App termination: stop every session (and its ssh process) synchronously.
    public func terminateAll() {
        // A deletion still in its Undo window is final now: don't leave its secrets behind.
        finalizeDeletion()
        for s in sessions.values { s.terminate() }
        sessions.removeAll()
    }

    var defaultCursorMode: CursorMode {
        CursorMode(rawValue: UserDefaults.standard.string(forKey: SettingsKey.cursorMode) ?? "") ?? .touch
    }

    // MARK: URLs

    /// Handles farsight://, vnc:// and ssh:// URLs opened from outside the app.
    ///
    /// Every link waits for confirmation in `pendingLink`, even one naming a saved computer:
    /// a web page shouldn't be able to open sessions (and their saved credentials) on its own.
    /// Returns nil; the session is made by `confirmPendingLink`.
    public func open(url: URL) -> RemoteSession? {
        guard let parsed = ConnectionURL(url) else {
            alertMessage = "Farsight can't open this link."
            return nil
        }
        // One confirmation at a time: links that arrive while one is showing are ignored.
        guard pendingLink == nil else { return nil }
        if let saved = savedMatch(for: parsed) {
            var link = PendingLink(url: parsed, screen: saved)
            link.isSaved = true
            pendingLink = link
        } else {
            pendingLink = PendingLink(url: parsed, screen: adHocScreen(for: parsed))
        }
        return nil
    }

    /// The user approved `pendingLink`.
    /// Only the link the user actually saw (by id) can be confirmed: a second link arriving just
    /// before the click must not swap the destination.
    public func confirmPendingLink(id: UUID) -> RemoteSession? {
        guard let link = pendingLink, link.id == id else { return nil }
        pendingLink = nil
        if link.isSaved { return makeSession(.saved(link.screen), observe: link.url.observe) }
        let session = makeSession(.adHoc(link.screen), observe: link.url.observe, credentials: link.credentials)
        if link.url.kind == .ssh, let pw = link.url.password { session.presetSSHPassword(pw) }
        return session
    }

    /// Quick Connect: typed by the user, so no confirmation, but still ad hoc.
    public func open(_ u: ConnectionURL) -> RemoteSession {
        if let saved = savedMatch(for: u) { return makeSession(.saved(saved), observe: u.observe) }
        let session = makeSession(.adHoc(adHocScreen(for: u)), observe: u.observe,
                                  credentials: u.kind == .ssh ? RFBCredentials() : RFBCredentials(username: u.username, password: u.password))
        if u.kind == .ssh, let pw = u.password { session.presetSSHPassword(pw) }
        return session
    }

    private func savedMatch(for u: ConnectionURL) -> SavedScreen? {
        if u.kind == .saved { return library.screen(matching: u.host) }
        if u.kind == .vnc { return library.screen(host: u.host, port: u.port ?? 5900) }
        return nil
    }

    private func adHocScreen(for u: ConnectionURL) -> SavedScreen {
        var screen = SavedScreen(name: u.host, host: u.host)
        screen.platform = .other
        screen.cursorMode = defaultCursorMode
        screen.sharedClipboard = false
        screen.username = u.kind == .ssh ? "" : (u.username ?? "")
        screen.authMethod = u.username == nil || u.kind == .ssh ? .vncPassword : .macUser
        if u.kind == .ssh {
            screen.ssh.enabled = true
            screen.ssh.host = u.host
            screen.ssh.port = u.port ?? 22
            screen.ssh.username = u.username ?? ""
            screen.ssh.usePassword = u.password != nil
            // A link may not pick which of the user's stored private keys gets used.
            screen.ssh.keyName = nil
            screen.port = u.vncPort
        } else {
            screen.port = u.port ?? 5900
        }
        if u.guest { screen.authMethod = .none }
        return screen
    }

    // MARK: Editing

    public func newScreen() {
        var s = SavedScreen(name: "", host: "")
        s.cursorMode = defaultCursorMode
        editingScreen = s
        isShowingEditor = true
    }

    public func edit(_ screen: SavedScreen) {
        editingScreen = screen
        isShowingEditor = true
    }

    public func save(_ screen: SavedScreen, password: String?, sshPassword: String? = nil) {
        let previous = library.screen(id: screen.id)
        library.upsert(screen)
        do {
            if let password {
                try credentials.setPassword(password.isEmpty ? nil : password, for: screen.id, binding: screen.passwordBinding)
            } else if let previous, previous.passwordBinding != screen.passwordBinding,
                      let kept = credentials.password(for: screen.id, binding: previous.passwordBinding) {
                // The user changed where this computer connects, here in the app: the saved
                // password follows. (Changes made to the file elsewhere don't move it.)
                try credentials.setPassword(kept, for: screen.id, binding: screen.passwordBinding)
            }
            if let sshPassword {
                try credentials.setSSHPassword(sshPassword.isEmpty ? nil : sshPassword, for: screen.id, binding: screen.sshPasswordBinding)
            } else if let previous, previous.sshPasswordBinding != screen.sshPasswordBinding,
                      let kept = credentials.sshPassword(for: screen.id, binding: previous.sshPasswordBinding) {
                try credentials.setSSHPassword(kept, for: screen.id, binding: screen.sshPasswordBinding)
            }
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    // MARK: Deletion with undo

    /// Deletes a computer. Its Keychain secrets are only erased once the Undo window passes.
    public func delete(_ screen: SavedScreen) {
        guard let removed = library.delete(screen.id) else { return }
        offerUndo(.computer(removed))
    }

    public func deleteGroup(_ id: UUID) {
        guard let r = library.deleteGroup(id) else { return }
        offerUndo(.group(r.group, members: r.members))
    }

    public func clearRecents() {
        offerUndo(.recents(library.clearRecents()))
    }

    public func undoLastDeletion() {
        guard let d = lastDeletion else { return }
        deletionTask?.cancel()
        lastDeletion = nil
        switch d {
        case .computer(let s): library.restore(s)
        case .group(let g, let members): library.restoreGroup(g, members: members)
        case .recents(let cleared): library.restoreRecents(cleared)
        }
    }

    private func offerUndo(_ d: UndoableDeletion) {
        finalizeDeletion()
        lastDeletion = d
        AccessibilityNotification.Announcement("\(d.message). Undo is available.").post()
        deletionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.finalizeDeletion()
        }
    }

    private func finalizeDeletion() {
        deletionTask?.cancel()
        if case .computer(let s) = lastDeletion {
            try? credentials.setPassword(nil, for: s.id, binding: "")
            try? credentials.setSSHPassword(nil, for: s.id, binding: "")
            ThumbnailStore.shared.remove(s.id)
        }
        lastDeletion = nil
    }

    public func wake(_ screen: SavedScreen) {
        do { try WakeOnLAN.wake(mac: screen.wakeOnLANAddress) }
        catch { alertMessage = error.localizedDescription }
    }
}

extension String {
    fileprivate func ifEmptyUse(_ fallback: String) -> String { isEmpty ? fallback : self }
}

extension SavedScreen {
    init(copying s: SavedScreen, host: String, port: UInt16) {
        self = s
        self.host = host
        self.port = port
    }
}

public enum SettingsKey {
    public static let storage = "storage"
    public static let cursorMode = "defaultCursorMode"
    public static let trackpadSpeed = "trackpadSpeed"
    public static let showShortcutBar = "showShortcutBar"
    public static let confirmDisconnect = "confirmDisconnect"
    public static let threeFingerSwipes = "threeFingerSwipes"
    public static let requireBiometrics = "requireBiometricsForSavedPasswords"
}
