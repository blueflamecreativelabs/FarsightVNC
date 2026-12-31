// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import FarsightRFB
#if canImport(Network)
import Network
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where a session connects.
public enum ConnectionTarget: Sendable, Equatable {
    case saved(SavedScreen)
    case address(host: String, port: UInt16)
    #if canImport(Network)
    case nearby(DiscoveredComputer)
    #endif

    public var displayName: String {
        switch self {
        case .saved(let s): return s.name
        case .address(let h, let p): return p == 5900 ? h : "\(h):\(p)"
        #if canImport(Network)
        case .nearby(let c): return c.name
        #endif
        }
    }

    /// Settings to use; ad-hoc targets get defaults.
    public var screen: SavedScreen {
        switch self {
        case .saved(let s): return s
        case .address(let h, let p):
            var s = SavedScreen(name: h, host: h, port: p)
            s.platform = .other
            s.authMethod = .vncPassword
            return s
        #if canImport(Network)
        case .nearby(let c):
            var s = SavedScreen(name: c.name, host: "\(c.name).local")
            s.platform = c.platform
            return s
        #endif
        }
    }
}

/// One live remote-desktop connection, observable by SwiftUI.
@MainActor @Observable
public final class RemoteSession: Identifiable {
    public enum State: Equatable, Sendable {
        case idle
        case connecting(String)
        case needsCredentials(needsUsername: Bool, message: String?)
        case connected
        case disconnected(String?)
    }

    public nonisolated let id = UUID()
    public let target: ConnectionTarget
    public private(set) var screen: SavedScreen
    public private(set) var state: State = .idle
    public private(set) var info: RFBServerInfo?
    public private(set) var framebuffer: Framebuffer?
    #if canImport(CoreGraphics)
    public private(set) var image: CGImage?
    public private(set) var cursorImage: CGImage?
    #endif
    public private(set) var cursor: RemoteCursor?
    public private(set) var remoteScreens: [RemoteScreen] = []
    public private(set) var statistics = RFBStatistics()
    public private(set) var frameCount = 0
    /// Progress / result of the last file upload, for display.
    public private(set) var transferStatus: String?

    /// 0 = all displays, n = display n (from ExtendedDesktopSize screens, left-to-right).
    public var selectedDisplay: Int = 0
    public var viewOnly: Bool { didSet { applyConfiguration() } }
    public var sharedClipboard: Bool
    public var colorQuality: ColorQuality { didSet { screen.colorQuality = colorQuality; applyConfiguration() } }

    /// Called with text the remote computer copied (only when shared clipboard is on).
    public var onRemoteClipboard: ((String) -> Void)?
    public var onBell: (() -> Void)?

    private let credentialStore: CredentialStore?
    private var client: RFBClient?
    private var tunnel: SSHTunnel?
    private var eventTask: Task<Void, Never>?
    private var pendingRemoteClipboard: String?
    private var lastRemoteClipboard: String?

    public init(target: ConnectionTarget, credentialStore: CredentialStore? = nil, observe: Bool = false) {
        self.target = target
        self.screen = target.screen
        self.credentialStore = credentialStore
        self.viewOnly = observe || target.screen.viewOnly
        self.sharedClipboard = target.screen.sharedClipboard
        self.colorQuality = target.screen.colorQuality
        if target.screen.rememberDisplay { selectedDisplay = target.screen.lastDisplay }
    }

    public var title: String { info?.name.isEmpty == false ? info!.name : target.displayName }

    /// Displays ordered left-to-right, top-to-bottom.
    public var displays: [RemoteScreen] {
        remoteScreens.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }
    }

    /// The part of the framebuffer currently shown.
    public var visibleRect: RFBRect {
        guard let fb = framebuffer else { return RFBRect(x: 0, y: 0, width: 0, height: 0) }
        let list = displays
        if selectedDisplay > 0, selectedDisplay <= list.count {
            return list[selectedDisplay - 1].frame.intersection(fb.bounds)
        }
        return fb.bounds
    }

    // MARK: Connect

    /// Connects, optionally with credentials entered at a prompt (they're saved when `remember` is true).
    public func connect(username: String? = nil, password: String? = nil, remember: Bool = false) async {
        await teardown()
        state = .connecting("Connecting to \(target.displayName)…")
        var screen = self.screen
        if let username { screen.username = username }
        let storedPassword = credentialStore?.password(for: screen.id)
        let creds = RFBCredentials(username: screen.username.isEmpty ? nil : screen.username,
                                   password: password ?? storedPassword)
        if remember, let password, case .saved = target { try? credentialStore?.setPassword(password, for: screen.id) }
        self.screen = screen

        do {
            let transport = try await makeTransport(for: screen)
            let host = screen.ssh.enabled ? screen.ssh.host.ifEmpty(screen.host) : screen.host
            let config = QualityPolicy.configuration(for: screen, host: host, viewOnly: viewOnly)
            let client = RFBClient(transport: transport, configuration: config, credentials: creds)
            state = .connecting("Authenticating…")
            let info = try await client.start()
            self.client = client
            self.info = info
            framebuffer = Framebuffer(width: info.width, height: info.height)
            state = .connected
            eventTask = Task { [weak self] in
                for await event in client.events { self?.handle(event) }
            }
        } catch let error as RFBError {
            await teardown()
            switch error {
            case .credentialsRequired(let needsUser):
                state = .needsCredentials(needsUsername: needsUser, message: nil)
            case .authenticationFailed(let reason):
                state = .needsCredentials(needsUsername: screen.authMethod == .macUser, message: reason)
            default:
                state = .disconnected(error.localizedDescription)
            }
        } catch {
            await teardown()
            state = .disconnected(error.localizedDescription)
        }
    }

    private func makeTransport(for screen: SavedScreen) async throws -> RFBTransport {
        #if canImport(Network)
        if screen.ssh.enabled {
            var opts = SSHTunnel.Options(sshHost: screen.ssh.host.ifEmpty(screen.host),
                                         username: screen.ssh.username.ifEmpty(screen.username))
            opts.sshPort = screen.ssh.port
            opts.targetPort = screen.port
            if let name = screen.ssh.keyName { opts.privateKey = credentialStore?.sshKey(named: name) }
            state = .connecting("Opening SSH tunnel…")
            let tunnel = SSHTunnel(options: opts)
            let port = try await tunnel.start()
            self.tunnel = tunnel
            let t = NetworkTransport(host: "127.0.0.1", port: port)
            try await t.open()
            return t
        }
        if case .nearby(let computer) = target {
            let t = NetworkTransport(endpoint: computer.endpoint)
            try await t.open()
            return t
        }
        let t = NetworkTransport(host: screen.host, port: screen.port)
        try await t.open()
        return t
        #else
        throw RFBError.connectionFailed("No network transport on this platform")
        #endif
    }

    // MARK: Events

    private func handle(_ event: RFBEvent) {
        switch event {
        case .framebufferUpdated(let fb, _):
            framebuffer = fb
            frameCount += 1
            #if canImport(CoreGraphics)
            image = fb.makeCGImage()
            #endif
        case .framebufferResized(let w, let h):
            info?.width = w; info?.height = h
        case .cursorChanged(let c):
            cursor = c
            #if canImport(CoreGraphics)
            cursorImage = c.makeCGImage()
            #endif
        case .screensChanged(let list):
            remoteScreens = list
            if selectedDisplay > list.count { selectedDisplay = 0 }
        case .desktopNameChanged(let name):
            info?.name = name
        case .bell:
            onBell?()
        case .clipboard(let text):
            guard sharedClipboard, text != lastRemoteClipboard else { return }
            lastRemoteClipboard = text
            onRemoteClipboard?(text)
        case .disconnected(let error):
            if case .connected = state { state = .disconnected(error?.localizedDescription) }
            Task { await self.teardown() }
        }
        if let client { Task { self.statistics = await client.statistics } }
    }

    // MARK: Input (coordinates are relative to `visibleRect`)

    public func pointer(x: Int, y: Int, buttons: UInt8) {
        guard let client, !viewOnly else { return }
        let r = visibleRect
        Task { await client.sendPointer(x: x + r.x, y: y + r.y, buttons: buttons) }
    }

    public func scroll(_ direction: RFBClient.ScrollDirection, x: Int, y: Int, steps: Int = 1) {
        guard let client, !viewOnly else { return }
        let r = visibleRect
        Task { await client.scroll(direction, x: x + r.x, y: y + r.y, steps: steps) }
    }

    public func key(_ keysym: UInt32, down: Bool) {
        guard let client, !viewOnly else { return }
        Task { await client.sendKey(keysym, down: down) }
    }

    public func send(_ shortcut: RemoteShortcut) {
        guard let client, !viewOnly else { return }
        let mods = shortcut.resolvedModifiers(screen.effectiveCommandKey)
        Task { await client.tapKey(shortcut.keysym, modifiers: mods) }
    }

    public func type(_ text: String) {
        guard let client, !viewOnly else { return }
        Task { await client.type(text) }
    }

    /// Pushes local clipboard text to the remote computer ("Send Clipboard").
    public func sendClipboard(_ text: String) {
        guard let client, !viewOnly else { return }
        lastRemoteClipboard = text
        Task { await client.sendClipboard(text) }
    }

    /// Requests the remote desktop be resized to fit the window (when the server supports it).
    public func requestRemoteSize(width: Int, height: Int) {
        guard let client else { return }
        Task { await client.requestDesktopSize(width: width, height: height) }
    }

    public func refresh() {
        guard let client else { return }
        Task { try? await client.requestUpdate(incremental: false) }
    }

    public func selectDisplay(_ n: Int) {
        selectedDisplay = max(0, min(n, displays.count))
    }

    private func applyConfiguration() {
        guard let client else { return }
        let config = QualityPolicy.configuration(for: screen, viewOnly: viewOnly)
        Task { try? await client.update(configuration: config) }
    }

    // MARK: File transfer

    /// Uploads dropped files over SSH (requires the screen's SSH tunnel settings).
    public func upload(files: [URL]) async {
        guard screen.ssh.enabled else {
            transferStatus = "File transfer needs an SSH connection — enable it in the screen's settings."
            return
        }
        let names = files.map(\.lastPathComponent).joined(separator: ", ")
        transferStatus = "Uploading \(names)…"
        let job = SCPUpload(ssh: screen.ssh, fallbackHost: screen.host, fallbackUsername: screen.username)
        do {
            try await job.run(files: files, privateKey: screen.ssh.keyName.flatMap { credentialStore?.sshKey(named: $0) })
            transferStatus = "Uploaded \(names) to ~/\(screen.ssh.uploadDirectory)"
        } catch {
            transferStatus = "Upload failed: \(error.localizedDescription)"
        }
    }

    public func clearTransferStatus() { transferStatus = nil }

    // MARK: Disconnect

    /// Runs the on-disconnect action (lock / log out) and closes the connection.
    public func disconnect(runAction: Bool = true) async {
        if runAction, let client, !viewOnly,
           let shortcut = RemoteShortcut.forDisconnectAction(screen.disconnectAction, platform: screen.platform) {
            await client.tapKey(shortcut.keysym, modifiers: shortcut.resolvedModifiers(screen.effectiveCommandKey))
            try? await Task.sleep(for: .milliseconds(250))
        }
        await teardown()
        state = .disconnected(nil)
    }

    private func teardown() async {
        eventTask?.cancel()
        eventTask = nil
        if let client { await client.disconnect() }
        client = nil
        tunnel?.stop()
        tunnel = nil
    }
}

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
