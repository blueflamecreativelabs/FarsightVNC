// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import SwiftUI
import FarsightCore
import FarsightRFB

/// App-wide state shared by every window.
@MainActor @Observable
public final class AppModel {
    public let library: Library
    public let credentials: CredentialStore
    public let nearby = NearbyBrowser()
    public private(set) var sessions: [UUID: RemoteSession] = [:]

    public var isShowingEditor = false
    public var editingScreen: SavedScreen?
    public var isShowingQuickConnect = false
    public var alertMessage: String?

    public init(library: Library? = nil, credentials: CredentialStore? = nil) {
        let storage = LibraryStorage(rawValue: UserDefaults.standard.string(forKey: SettingsKey.storage) ?? "") ?? .local
        self.library = library ?? Library(fileURL: Library.defaultURL(storage: storage))
        #if canImport(Security)
        self.credentials = credentials ?? KeychainCredentialStore(synchronizable: storage == .iCloud)
        #else
        self.credentials = credentials ?? MemoryCredentialStore()
        #endif
    }

    // MARK: Sessions

    /// Creates (but does not yet connect) a session; the session window/screen connects on appear.
    @discardableResult
    public func makeSession(_ target: ConnectionTarget, observe: Bool = false) -> RemoteSession {
        let session = RemoteSession(target: target, credentialStore: credentials, observe: observe)
        sessions[session.id] = session
        switch target {
        case .saved(let s): library.markConnected(s.id)
        case .address(let h, let p): library.addRecent(host: h, port: p, username: nil)
        default: break
        }
        return session
    }

    public func session(_ id: UUID) -> RemoteSession? { sessions[id] }

    public func close(_ id: UUID) async {
        guard let s = sessions[id] else { return }
        await s.disconnect()
        if case .saved(let screen) = s.target { library.markConnected(screen.id, display: s.selectedDisplay) }
        sessions[id] = nil
    }

    // MARK: URLs

    /// Handles farsight://, vnc:// and ssh:// URLs. Returns the session to show.
    public func open(url: URL) -> (session: RemoteSession, credentials: (String?, String?))? {
        guard let parsed = ConnectionURL(url) else {
            alertMessage = "Unsupported link: \(url.absoluteString)"
            return nil
        }
        return open(parsed)
    }

    public func open(_ u: ConnectionURL) -> (session: RemoteSession, credentials: (String?, String?)) {
        if u.kind == .saved, let saved = library.screen(matching: u.host) {
            return (makeSession(.saved(saved), observe: u.observe), (u.username, u.password))
        }
        var screen = SavedScreen(name: u.host, host: u.host)
        screen.platform = .other
        screen.username = u.username ?? ""
        screen.authMethod = u.username == nil ? .vncPassword : .macUser
        if u.kind == .ssh {
            screen.ssh.enabled = true
            screen.ssh.host = u.host
            screen.ssh.port = u.port ?? 22
            screen.ssh.username = u.username ?? ""
            screen.ssh.keyName = u.sshKeyName
            screen.port = u.vncPort
        } else {
            screen.port = u.port ?? 5900
        }
        if u.guest { screen.authMethod = .none }
        library.addRecent(host: u.host, port: screen.port, username: u.username, viaSSH: u.kind == .ssh)
        let s = RemoteSession(target: .saved(screen), credentialStore: credentials, observe: u.observe)
        sessions[s.id] = s
        return (s, (u.username, u.password))
    }

    // MARK: Editing

    public func newScreen() {
        editingScreen = SavedScreen(name: "", host: "")
        isShowingEditor = true
    }

    public func edit(_ screen: SavedScreen) {
        editingScreen = screen
        isShowingEditor = true
    }

    public func save(_ screen: SavedScreen, password: String?) {
        library.upsert(screen)
        if let password { try? credentials.setPassword(password.isEmpty ? nil : password, for: screen.id) }
    }

    public func delete(_ screen: SavedScreen) {
        library.delete(screen.id)
        try? credentials.setPassword(nil, for: screen.id)
    }

    public func wake(_ screen: SavedScreen) {
        do { try WakeOnLAN.wake(mac: screen.wakeOnLANAddress) }
        catch { alertMessage = error.localizedDescription }
    }
}

public enum SettingsKey {
    public static let storage = "storage"
    public static let cursorMode = "defaultCursorMode"
    public static let trackpadSpeed = "trackpadSpeed"
    public static let showShortcutBar = "showShortcutBar"
    public static let confirmDisconnect = "confirmDisconnect"
    public static let scaleToFit = "scaleToFit"
}
