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
    /// A computer described by a link or Quick Connect input, not saved by the user. It never
    /// gets saved-computer privileges (pinned auth, stored SSH keys, file transfer).
    case adHoc(SavedScreen)
    case address(host: String, port: UInt16)
    #if canImport(Network)
    case nearby(DiscoveredComputer)
    #endif

    public var displayName: String {
        switch self {
        case .saved(let s), .adHoc(let s): return s.name
        case .address(let h, let p): return p == 5900 ? h : "\(h):\(p)"
        #if canImport(Network)
        case .nearby(let c): return c.name
        #endif
        }
    }

    /// Saved computers pin their authentication method; ad-hoc targets don't.
    public var isSaved: Bool { if case .saved = self { return true } else { return false } }

    /// Settings to use; ad-hoc targets get conservative defaults (no shared clipboard).
    public var screen: SavedScreen {
        switch self {
        case .saved(let s): return s
        case .adHoc(let s): return s
        case .address(let h, let p):
            var s = SavedScreen(name: h, host: h, port: p)
            s.platform = .other
            s.authMethod = .vncPassword
            s.sharedClipboard = false
            return s
        #if canImport(Network)
        case .nearby(let c):
            var s = SavedScreen(name: c.name, host: "")
            s.bonjourName = c.name
            s.platform = c.platform
            s.authMethod = c.platform.defaultAuthMethod
            s.sharedClipboard = false
            return s
        #endif
        }
    }
}

/// What the user asked the clipboard bridge to do.
public enum ClipboardCommand: Sendable {
    /// "Send My Clipboard".
    case send
    /// "Get Remote Clipboard".
    case receive
    /// The user pressed ⌘V in the session: make sure the remote side has the local text first.
    case willPaste
}

/// One live remote-desktop connection, observable by SwiftUI.
@MainActor @Observable
public final class RemoteSession: Identifiable {
    public enum State: Equatable, Sendable {
        case idle
        case connecting(String)
        case needsCredentials(needsUsername: Bool, message: String?)
        /// The SSH tunnel needs a password for its user.
        case needsSSHPassword(message: String?)
        /// First connection to an SSH host: show the fingerprints and ask before trusting them.
        case needsHostKeyApproval(HostKeyPrompt)
        case connected
        case disconnected(String?)
    }

    public nonisolated let id = UUID()
    public let target: ConnectionTarget
    public private(set) var screen: SavedScreen
    public private(set) var state: State = .idle
    public private(set) var info: RFBServerInfo?
    /// Size of the remote desktop (the frame itself is not retained, to keep memory flat).
    public private(set) var framebufferBounds = RFBRect(x: 0, y: 0, width: 0, height: 0)
    #if canImport(CoreGraphics)
    public private(set) var image: CGImage?
    public private(set) var cursorImage: CGImage?
    #endif
    public private(set) var cursor: RemoteCursor?
    /// Increments whenever the cursor shape changes, so views rebuild it only then.
    public private(set) var cursorGeneration = 0
    public private(set) var remoteScreens: [RemoteScreen] = []
    public private(set) var statistics = RFBStatistics()
    public private(set) var frameCount = 0
    /// Progress / result of the last file upload, for display.
    public private(set) var transferStatus: String?

    /// 0 = all displays, n = display n (from ExtendedDesktopSize screens, left-to-right).
    public var selectedDisplay: Int = 0
    public var viewOnly: Bool { didSet { applyConfiguration() } }
    public var sharedClipboard: Bool { didSet { if sharedClipboard != oldValue { applyConfiguration() } } }
    public var colorQuality: ColorQuality { didSet { screen.colorQuality = colorQuality; applyConfiguration() } }
    public var cursorMode: CursorMode

    /// Called with text the remote computer copied (only when shared clipboard is on).
    public var onRemoteClipboard: ((String) -> Void)?
    /// Clipboard actions from menus and the keyboard, handled by the UI's clipboard bridge
    /// (the pasteboard lives in the UI layer).
    public var onClipboardCommand: ((ClipboardCommand) -> Void)?
    /// Asked before a saved password is read from the Keychain (the "Require Touch ID" setting);
    /// the argument completes "Farsight wants to …". Returning false keeps saved passwords
    /// unused, and Farsight asks for the password instead.
    public var authorizeSavedPasswords: (@MainActor (String) async -> Bool)?
    /// Set once the user approved using saved passwords for this session, so reconnects
    /// don't ask again.
    private var savedPasswordsApproved = false
    private var savedPasswordsRefused = false
    public var onBell: (() -> Void)?

    /// Delays before each reconnect attempt: about a minute in all, long enough to ride out a
    /// Wi-Fi switch or a Mac waking up.
    public static let reconnectDelays: [Double] = [1, 2, 4, 8, 15, 30]
    public static var maxReconnectAttempts: Int { reconnectDelays.count }

    private let credentialStore: CredentialStore?
    private var initialCredentials: RFBCredentials?
    private var lastCredentials: RFBCredentials?
    private var client: RFBClient?
    private var tunnel: SSHTunnel?
    /// The tunnel being started right now, so Cancel can stop it mid-handshake.
    /// Whether this session has ever reached `.connected` (distinguishes "couldn't connect"
    /// from "connection lost").
    public private(set) var hasConnected = false
    private var startingTunnel: SSHTunnel?
    private var startingClient: RFBClient?
    private var eventTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?
    private var inputTask: Task<Void, Never>?
    private var input: AsyncStream<Input>.Continuation?
    private var reconnectTask: Task<Void, Never>?
    private var lastRemoteClipboard: String?
    private var effectiveHost: String
    /// Bumped by every connect/disconnect; stale async work compares and bails out.
    private var generation = 0
    private var userDisconnected = false

    /// Input is funnelled through one queue drained by one task, so events reach the server in
    /// exactly the order the user produced them.
    private enum Input: Sendable {
        case pointer(x: Int, y: Int, buttons: UInt8)
        /// A run of pointer moves, collapsed to its latest position (see `PointerCoalescer`).
        case pointerMove(Int)
        case scroll(RFBClient.ScrollDirection, x: Int, y: Int, steps: Int)
        case key(UInt32, down: Bool)
        case tap(UInt32, modifiers: [UInt32])
        case type(String)
        case clipboard(String)
        case release([UInt32])
    }

    public init(target: ConnectionTarget, credentialStore: CredentialStore? = nil, observe: Bool = false,
                credentials: RFBCredentials? = nil) {
        self.target = target
        self.screen = target.screen
        self.credentialStore = credentialStore
        self.initialCredentials = credentials
        self.viewOnly = observe || target.screen.viewOnly
        self.sharedClipboard = target.screen.sharedClipboard
        self.colorQuality = target.screen.colorQuality
        self.cursorMode = target.screen.cursorMode
        self.effectiveHost = target.screen.host
        if target.screen.rememberDisplay { selectedDisplay = target.screen.lastDisplay }
    }

    /// The window title. A saved computer always shows the name the user gave it: the server's
    /// desktop name is attacker-controlled and could impersonate another saved computer.
    public var title: String {
        if target.isSaved { return target.displayName }
        let serverName = ServerText.sanitize(info?.name ?? "", limit: 60)
        return serverName.isEmpty ? target.displayName : serverName
    }

    public var isConnected: Bool { state == .connected }

    /// The session isn't tunnelled and leaves the local network (and no encrypted overlay such
    /// as Tailscale protects it): worth telling the user. Nearby/Bonjour computers are local.
    public var isUnencryptedRemote: Bool {
        if screen.ssh.enabled { return false }
        if screen.bonjourName != nil && screen.host.isEmpty { return false }
        #if canImport(Network)
        if case .nearby = target { return false }
        #endif
        return NetworkLocality.needsEncryptionWarning(screen.host)
    }

    /// Displays ordered left-to-right, top-to-bottom.
    public var displays: [RemoteScreen] {
        remoteScreens.sorted { ($0.frame.x, $0.frame.y) < ($1.frame.x, $1.frame.y) }
    }

    /// The part of the framebuffer currently shown.
    public var visibleRect: RFBRect {
        let list = displays
        if selectedDisplay > 0, selectedDisplay <= list.count {
            return list[selectedDisplay - 1].frame.intersection(framebufferBounds)
        }
        return framebufferBounds
    }

    // MARK: Connect

    /// Connects, optionally with credentials entered at a prompt (saved when `remember` is true).
    public func connect(username: String? = nil, password: String? = nil, remember: Bool = false) async {
        reconnectTask?.cancel()
        reconnectTask = nil
        var screen = self.screen
        if let username { screen.username = username }
        let typed = password ?? initialCredentials?.password
        let savedAllowed = typed == nil ? await mayUseSavedPasswords() : true
        if !savedAllowed {
            // Touch ID declined or cancelled: ask for the password rather than failing.
            self.screen = screen
            state = .needsCredentials(needsUsername: screen.authMethod == .macUser && screen.username.isEmpty,
                                      message: "Saved passwords stay locked until you approve with Touch ID. Enter the password to connect.")
            return
        }
        let stored = typed == nil ? credentialStore?.password(for: screen.id, binding: screen.passwordBinding) : nil
        let creds = RFBCredentials(username: (username ?? initialCredentials?.username ?? screen.username).nilIfEmpty,
                                   password: password ?? initialCredentials?.password ?? stored)
        // Link credentials are kept until a connection succeeds, so a detour through host-key
        // approval or the SSH password prompt doesn't lose them.
        if remember, let password, target.isSaved {
            do { try credentialStore?.setPassword(password, for: screen.id, binding: screen.passwordBinding) }
            catch { transferStatus = error.localizedDescription }
        }
        self.screen = screen
        _ = await establish(credentials: creds, status: "Connecting to \(target.displayName)…")
    }

    /// Whether saved passwords may be read now, asking the authorizer (Touch ID) first when one
    /// is set and something is actually saved for this computer.
    private func mayUseSavedPasswords() async -> Bool {
        guard let authorize = authorizeSavedPasswords, !savedPasswordsApproved else { return true }
        guard let store = credentialStore, store.hasSavedPassword(for: screen.id) else { return true }
        let approved = await authorize("use the saved password for “\(target.displayName)”")
        savedPasswordsApproved = approved
        savedPasswordsRefused = !approved
        return approved
    }

    /// Saved SSH password, unless the user declined to unlock saved passwords.
    private var savedSSHPassword: String? {
        guard !savedPasswordsRefused else { return nil }
        if authorizeSavedPasswords != nil && !savedPasswordsApproved,
           credentialStore?.hasSavedPassword(for: screen.id) == true { return nil }
        return credentialStore?.sshPassword(for: screen.id, binding: screen.sshPasswordBinding)
    }

    /// Stops a connection attempt in progress.
    public func cancel() {
        generation += 1
        sshPassword = nil
        reconnectTask?.cancel()
        let old = detach()
        Task { await Self.shutDown(old) }
        state = .disconnected(nil)
    }

    /// Trusts the SSH host key the user just reviewed, then connects.
    public func approveHostKey(_ prompt: HostKeyPrompt) async {
        do { try HostKeys.trust(prompt) } catch {
            state = .disconnected("Couldn't save the host key: \(error.localizedDescription)")
            return
        }
        await connect()
    }

    /// Supplies the SSH password (optionally saving it in the Keychain) and connects.
    public func provideSSHPassword(_ password: String, remember: Bool) async {
        sshPassword = password
        if remember, target.isSaved {
            do { try credentialStore?.setSSHPassword(password, for: screen.id, binding: screen.sshPasswordBinding) }
            catch { transferStatus = error.localizedDescription }
        }
        await connect()
    }
    /// An SSH password supplied up front (e.g. `ssh://user:pass@host`), used for this session only.
    public func presetSSHPassword(_ password: String) { sshPassword = password }

    /// The SSH password typed at the prompt, kept in memory for this session only so
    /// reconnects don't ask again. Cleared when it's rejected.
    private var sshPassword: String?

    /// Returns true when connected.
    private func establish(credentials creds: RFBCredentials, status: String, quiet: Bool = false) async -> Bool {
        generation += 1
        let gen = generation
        userDisconnected = false
        await Self.shutDown(detach())
        guard gen == generation else { return false }
        state = .connecting(status)
        let screen = self.screen
        var newTunnel: SSHTunnel?
        var newClient: RFBClient?
        // Until it finishes, the attempt's tunnel and client stay reachable from detach(), so
        // Cancel or quitting mid-handshake stops ssh instead of orphaning it.
        defer {
            if let t = newTunnel, startingTunnel === t { startingTunnel = nil }
            if let c = newClient, startingClient === c { startingClient = nil }
        }
        /// A transient failure: during quiet reconnects keep showing progress.
        func fail(_ message: String) { state = quiet ? .connecting(status) : .disconnected(message) }

        do {
            let (transport, tunnel) = try await makeTransport(for: screen, generation: gen)
            newTunnel = tunnel
            guard gen == generation else { tunnel?.stop(); await transport.close(); return false }
            effectiveHost = screen.ssh.enabled ? screen.ssh.host.ifEmpty(screen.host) : screen.host
            var config = QualityPolicy.configuration(for: screen, host: effectiveHost, viewOnly: viewOnly,
                                                     pinSecurity: target.isSaved)
            config.receiveClipboard = sharedClipboard
            let client = RFBClient(transport: transport, configuration: config, credentials: creds)
            newClient = client
            startingClient = client
            state = .connecting(screen.ssh.enabled ? "Signing in through the secure tunnel…" : "Signing in…")
            let info = try await client.start()
            guard gen == generation else { await client.disconnect(); tunnel?.stop(); return false }

            self.client = client
            self.tunnel = tunnel
            self.info = info
            lastCredentials = creds
            initialCredentials = nil
            hasConnected = true
            framebufferBounds = RFBRect(x: 0, y: 0, width: info.width, height: info.height)
            inferPlatform(from: info)
            startPipelines(client: client, generation: gen)
            state = .connected
            return true
        } catch let error as RFBError {
            newTunnel?.stop()
            guard gen == generation else { return false }
            switch error {
            case .credentialsRequired(let needsUser):
                state = .needsCredentials(needsUsername: needsUser, message: nil)
            case .authenticationFailed(let reason):
                state = .needsCredentials(needsUsername: screen.authMethod == .macUser || creds.username != nil,
                                          message: Self.signInFailureMessage(serverReason: reason, name: target.displayName))
            default:
                fail(ConnectionErrorCopy.describe(error, name: target.displayName))
            }
            return false
        } catch let error as SSHTunnelError {
            newTunnel?.stop()
            guard gen == generation else { return false }
            switch error {
            case .unknownHostKey(let prompt): state = .needsHostKeyApproval(prompt)
            case .unsupportedPlatform:
                state = .disconnected("“\(target.displayName)” is set to connect through an SSH tunnel, which only Farsight for Mac can do. Edit the computer and turn off SSH to connect directly, ideally over a VPN.")
            case .exited(let m) where m.contains("Permission denied") && !screen.ssh.usePassword && !target.isSaved:
                // An unsaved ssh:// target without a password: the server may only accept
                // passwords, so ask instead of dead-ending on "Permission denied".
                self.screen.ssh.usePassword = true
                state = .needsSSHPassword(message: nil)
            case .exited(let m) where m.contains("Permission denied") && screen.ssh.usePassword:
                let hadPassword = sshPassword != nil || savedSSHPassword != nil
                sshPassword = nil
                state = .needsSSHPassword(message: hadPassword && !m.contains("password required")
                                          ? "The SSH password was not accepted." : nil)
            default: fail(ConnectionErrorCopy.describe(error, name: target.displayName))
            }
            return false
        } catch is CancellationError {
            newTunnel?.stop()
            // The task was cancelled without cancel()/disconnect() (e.g. the view went away):
            // don't leave the session on "Connecting…".
            if gen == generation { state = .disconnected(nil) }
            return false
        } catch {
            newTunnel?.stop()
            guard gen == generation else { return false }
            fail(ConnectionErrorCopy.describe(error, name: target.displayName))
            return false
        }
    }

    /// The server's failure text is attacker-controlled: keep it short, strip control and
    /// bidi characters, and attribute it so it can't pose as Farsight's own instructions.
    nonisolated static func signInFailureMessage(serverReason: String?, name: String) -> String {
        let base = "The password or account name wasn't accepted."
        let short = ServerText.sanitize(serverReason ?? "", limit: 120)
        guard !short.isEmpty else { return base }
        return "\(base) Message from \(name): “\(short)”"
    }

    private func inferPlatform(from info: RFBServerInfo) {
        guard !target.isSaved, screen.platform == .other else { return }
        if info.isAppleServer || info.securityType == .appleRemoteDesktop {
            screen.platform = .mac
        }
    }

    private func startPipelines(client: RFBClient, generation gen: Int) {
        eventTask = Task { [weak self] in
            for await event in client.events {
                guard let self, self.generation == gen else { return }
                self.handle(event, client: client)
            }
        }
        let (stream, continuation) = AsyncStream.makeStream(of: Input.self, bufferingPolicy: .unbounded)
        input = continuation
        let moves = PointerCoalescer()
        pointerMoves = moves
        lastButtons = 0
        inputTask = Task {
            for await i in stream {
                switch i {
                case .pointer(let x, let y, let b): await client.sendPointer(x: x, y: y, buttons: b)
                case .pointerMove(let id):
                    if let p = moves.take(id) { await client.sendPointer(x: p.x, y: p.y, buttons: p.buttons) }
                case .scroll(let d, let x, let y, let n): await client.scroll(d, x: x, y: y, steps: n)
                case .key(let k, let down): await client.sendKey(k, down: down)
                case .tap(let k, let mods): await client.tapKey(k, modifiers: mods)
                case .type(let t): await client.type(t)
                case .clipboard(let t): await client.sendClipboard(t)
                case .release(let keys): await client.releaseAll(keys: keys)
                }
            }
        }
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                let s = await client.statistics
                guard let self, self.generation == gen else { return }
                if s != self.statistics { self.statistics = s }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func makeTransport(for screen: SavedScreen, generation gen: Int) async throws -> (RFBTransport, SSHTunnel?) {
        #if canImport(Network)
        if screen.ssh.enabled {
            var opts = SSHTunnel.Options(sshHost: screen.ssh.host.ifEmpty(screen.host),
                                         username: screen.ssh.username.ifEmpty(screen.username))
            opts.sshPort = screen.ssh.port
            opts.targetPort = screen.port
            // Keys named by a link are honoured only for computers the user saved, and unsaved
            // computers see no identities beyond what Farsight passes.
            if let name = screen.ssh.keyName, target.isSaved { opts.privateKey = credentialStore?.sshKey(named: name) }
            opts.restrictIdentities = !target.isSaved
            if screen.ssh.usePassword {
                guard let pw = sshPassword ?? savedSSHPassword else {
                    throw SSHTunnelError.exited("Permission denied (password required)")
                }
                opts.password = pw
            }
            state = .connecting("Opening a secure tunnel to \(opts.sshHost)…")
            let tunnel = SSHTunnel(options: opts)
            startingTunnel = tunnel   // establish() clears it once the attempt finishes
            do {
                let socket = try await tunnel.start()
                guard gen == generation else { throw CancellationError() }
                let t = NetworkTransport(unixSocketPath: socket)
                try await t.open()
                return (t, tunnel)
            } catch {
                tunnel.stop()
                if startingTunnel === tunnel { startingTunnel = nil }
                throw error
            }
        }
        if case .nearby(let computer) = target {
            let t = NetworkTransport(endpoint: computer.endpoint)
            try await t.open()
            return (t, nil)
        }
        if let name = screen.bonjourName, screen.host.isEmpty {
            let t = NetworkTransport(endpoint: .service(name: name, type: "_rfb._tcp", domain: "local.", interface: nil))
            try await t.open()
            return (t, nil)
        }
        let t = NetworkTransport(host: screen.host, port: screen.port)
        try await t.open()
        return (t, nil)
        #else
        throw RFBError.connectionFailed("No network transport on this platform")
        #endif
    }

    // MARK: Events

    private func handle(_ event: RFBEvent, client: RFBClient) {
        switch event {
        case .frameReady:
            renderPendingFrame(client: client)
        case .framebufferResized(let w, let h):
            info?.width = w; info?.height = h
            framebufferBounds = RFBRect(x: 0, y: 0, width: w, height: h)
        case .cursorChanged(let c):
            cursor = c
            cursorGeneration += 1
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
            let wasConnected = state == .connected
            let old = detach()
            Task { await Self.shutDown(old) }
            if wasConnected && !userDisconnected, let creds = lastCredentials {
                // Leave .connected now: the UI must not show a live screen that drops input.
                state = .connecting("Connection lost. Reconnecting…")
                scheduleReconnect(credentials: creds, reason: error)
            } else if wasConnected {
                state = .disconnected(error.map { ConnectionErrorCopy.describe($0, name: target.displayName) })
            }
        }
    }

    /// Converts the latest decoded frame to an image off the main actor (a 4K frame is ~33 MB
    /// to copy), one at a time. Frames that arrive meanwhile wait in the slot and are coalesced,
    /// so a slow display never builds a backlog.
    private func renderPendingFrame(client: RFBClient) {
        guard !isRenderingFrame, let f = client.frames.take() else { return }
        isRenderingFrame = true
        let gen = generation
        Task { [weak self] in
            #if canImport(CoreGraphics)
            let rendered = await Self.render(f.framebuffer)
            #endif
            guard let self else { return }
            self.isRenderingFrame = false
            if self.generation == gen {
                self.frameCount += 1
                #if canImport(CoreGraphics)
                self.image = rendered?.image
                #endif
            }
            // Whatever connection is current now may have a frame waiting (and, because its
            // slot is full, won't announce another one).
            if let current = self.client { self.renderPendingFrame(client: current) }
        }
    }
    private var isRenderingFrame = false

    #if canImport(CoreGraphics)
    private struct RenderedImage: @unchecked Sendable { let image: CGImage }
    private nonisolated static func render(_ fb: Framebuffer) async -> RenderedImage? {
        fb.makeCGImage().map(RenderedImage.init)
    }
    #endif

    /// Re-establishes a dropped connection with the credentials that worked, backing off.
    private func scheduleReconnect(credentials: RFBCredentials, reason: RFBError?) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            for attempt in 1...Self.maxReconnectAttempts {
                try? await Task.sleep(for: .seconds(Self.reconnectDelays[attempt - 1]))
                guard let self, !Task.isCancelled else { return }
                // Quiet: a failed attempt stays on "Reconnecting…" instead of flashing the
                // disconnected screen between tries.
                let ok = await self.establish(credentials: credentials,
                                              status: "Connection lost. Reconnecting (attempt \(attempt) of \(Self.maxReconnectAttempts))…",
                                              quiet: true)
                if ok || Task.isCancelled { return }
                // States that need the user: stop retrying and leave the prompt up.
                switch self.state {
                case .needsCredentials, .needsHostKeyApproval, .needsSSHPassword: return
                default: break
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.state = .disconnected(reason.map { ConnectionErrorCopy.describe($0, name: self.target.displayName) }
                                       ?? "The connection to \(self.target.displayName) was lost.")
        }
    }

    /// Call when the app returns to the foreground or the Mac wakes: forces a round-trip so a
    /// connection that died while suspended is noticed (and reconnected) right away.
    public func checkConnection() {
        guard let client, state == .connected else { return }
        Task { try? await client.requestUpdate(incremental: true) }
    }

    // MARK: Input (coordinates are relative to `visibleRect`)

    private func enqueue(_ i: Input) {
        guard !viewOnly, state == .connected else { return }
        // Anything that isn't a plain move ends the current run of moves, so it stays ordered
        // after them and later moves can't jump ahead of it.
        pointerMoves?.seal()
        input?.yield(i)
    }

    public func pointer(x: Int, y: Int, buttons: UInt8) {
        let r = visibleRect
        let (px, py) = (x + r.x, y + r.y)
        if buttons == lastButtons, let moves = pointerMoves {
            // Plain move (or drag with unchanged buttons): on a slow link only the latest
            // position matters, so moves collapse instead of queueing up and replaying.
            guard !viewOnly, state == .connected else { return }
            if let id = moves.offer(x: px, y: py, buttons: buttons) { input?.yield(.pointerMove(id)) }
            return
        }
        lastButtons = buttons
        enqueue(.pointer(x: px, y: py, buttons: buttons))
    }
    private var pointerMoves: PointerCoalescer?
    private var lastButtons: UInt8 = 0

    public func scroll(_ direction: RFBClient.ScrollDirection, x: Int, y: Int, steps: Int = 1) {
        let r = visibleRect
        enqueue(.scroll(direction, x: x + r.x, y: y + r.y, steps: steps))
    }

    public func key(_ keysym: UInt32, down: Bool) { enqueue(.key(keysym, down: down)) }

    public func send(_ shortcut: RemoteShortcut) {
        enqueue(.tap(shortcut.keysym, modifiers: shortcut.resolvedModifiers(screen.effectiveCommandKey)))
    }

    public func type(_ text: String) { enqueue(.type(text)) }

    /// Handles ⌘V for computers where Super+V doesn't paste. Windows pastes on Ctrl+V; X11
    /// desktops on Shift+Insert, which xterm, GTK and Qt apps all honour (Ctrl+V is "literal
    /// next" in terminals). The held ⌘ key is lifted around the chord so it can't turn it into
    /// a different shortcut. Returns false for Macs, where ⌘V itself pastes.
    public func pasteOnRemote() -> Bool {
        let chord: (key: UInt32, modifier: UInt32)
        switch screen.platform {
        case .mac: return false
        case .windows: chord = (0x76, KeySym.controlL) // v
        case .linux, .raspberryPi, .other: chord = (KeySym.insert, KeySym.shiftL)
        }
        let command = screen.effectiveCommandKey.leftKeysym
        enqueue(.key(command, down: false))
        enqueue(.tap(chord.key, modifiers: [chord.modifier]))
        enqueue(.key(command, down: true))
        return true
    }

    /// Releases held keys and mouse buttons (focus loss, app switch).
    public func releaseAll(keys: [UInt32]) { enqueue(.release(keys)) }

    /// Pushes local clipboard text to the remote computer ("Send Clipboard").
    public func sendClipboard(_ text: String) {
        lastRemoteClipboard = text
        enqueue(.clipboard(text))
    }

    /// Changes how ⌘ is sent for the rest of the session (and remembers it for saved computers).
    public var commandKey: CommandKeyMapping {
        get { screen.effectiveCommandKey }
        set { screen.commandKey = newValue }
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
        var config = QualityPolicy.configuration(for: screen, host: effectiveHost, viewOnly: viewOnly,
                                                 pinSecurity: target.isSaved)
        config.receiveClipboard = sharedClipboard
        Task { try? await client.update(configuration: config) }
    }

    // MARK: File transfer

    /// Uploads dropped files over SSH (requires the computer's SSH tunnel settings).
    public func upload(files: [URL]) async {
        guard target.isSaved else {
            transferStatus = "File upload works with saved computers that connect through SSH. Save this computer first."
            return
        }
        guard screen.ssh.enabled else {
            transferStatus = "File upload needs an SSH connection. Turn on “Connect through SSH” in this computer's settings."
            return
        }
        if screen.ssh.usePassword && screen.ssh.keyName == nil {
            transferStatus = "File transfer needs an SSH key or ssh-agent. This computer signs in to SSH with a password, which uploads can't use yet."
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
        userDisconnected = true
        reconnectTask?.cancel()
        if runAction, let client, !viewOnly, state == .connected,
           let shortcut = RemoteShortcut.forDisconnectAction(screen.disconnectAction, platform: screen.platform) {
            await client.tapKey(shortcut.keysym, modifiers: shortcut.resolvedModifiers(screen.effectiveCommandKey))
            try? await Task.sleep(for: .milliseconds(250))
        }
        generation += 1
        sshPassword = nil
        await Self.shutDown(detach())
        state = .disconnected(nil)
    }

    /// Synchronous teardown for app termination: stops the SSH process immediately.
    public func terminate() {
        userDisconnected = true
        sshPassword = nil
        generation += 1
        reconnectTask?.cancel()
        let old = detach()
        old.tunnel?.stop()
        Task { await Self.shutDown(old) }
    }

    private typealias Resources = (client: RFBClient?, tunnel: SSHTunnel?)

    /// Detaches everything belonging to the current connection (synchronously, so a later
    /// connection can never be torn down by a stale cleanup) and returns it for shutdown.
    private func detach() -> Resources {
        eventTask?.cancel(); eventTask = nil
        statsTask?.cancel(); statsTask = nil
        input?.finish(); input = nil
        pointerMoves = nil
        inputTask?.cancel(); inputTask = nil
        startingTunnel?.stop(); startingTunnel = nil
        let old = (client ?? startingClient, tunnel)
        startingClient = nil
        client = nil
        tunnel = nil
        return old
    }

    private static func shutDown(_ r: Resources) async {
        if let c = r.client { await c.disconnect() }
        r.tunnel?.stop()
    }
}

/// Collapses consecutive pointer moves into one pending position. The producer (main actor)
/// offers moves; the input task takes them when it reaches the run's marker in the queue.
final class PointerCoalescer: @unchecked Sendable {
    struct Position: Equatable { var x: Int; var y: Int; var buttons: UInt8 }
    private let lock = NSLock()
    private var pending: [Int: Position] = [:]
    private var openRun: Int?
    private var nextID = 0

    /// Records a move. Returns a new run id when a marker must be queued, nil when the move
    /// was folded into a run that is already queued.
    func offer(x: Int, y: Int, buttons: UInt8) -> Int? {
        lock.withLock {
            let p = Position(x: x, y: y, buttons: buttons)
            if let open = openRun { pending[open] = p; return nil }
            nextID += 1
            pending[nextID] = p
            openRun = nextID
            return nextID
        }
    }

    /// Closes the current run: later moves start a new one, queued behind whatever comes next.
    func seal() { lock.withLock { openRun = nil } }

    func take(_ id: Int) -> Position? {
        lock.withLock {
            if openRun == id { openRun = nil }
            return pending.removeValue(forKey: id)
        }
    }
}

/// Turns transport and protocol failures into messages that say what to do next.
public enum ConnectionErrorCopy {
    public static func describe(_ error: Error, name: String) -> String {
        guard let rfb = error as? RFBError else { return error.localizedDescription }
        switch rfb {
        case .connectionFailed(let m):
            let lower = m.lowercased()
            if lower.contains("refused") {
                return "\(name) refused the connection. Make sure Screen Sharing (or its VNC server) is turned on."
            }
            if lower.contains("timed out") || lower.contains("unreachable") || lower.contains("host is down") {
                return "\(name) isn't reachable. Check the address and your network or VPN."
            }
            if lower.contains("nodename") || lower.contains("dns") || lower.contains("not known") {
                return "Couldn't find “\(name)”. Check the computer's name or address."
            }
            if lower.contains("local network") || lower.contains("policy") {
                return "Farsight isn't allowed to reach devices on your local network. Turn on Local Network access for Farsight in Settings › Privacy & Security."
            }
            if lower.contains("did not respond") {
                return "\(name) accepted the connection but didn't respond. It may not be a screen-sharing server."
            }
            return "Couldn't connect to \(name): \(m)"
        case .closed:
            return "\(name) closed the connection."
        case .noSupportedSecurityType:
            return "\(name) asked for a sign-in method Farsight doesn't support."
        case .protocolViolation(let m):
            return "\(name) sent data Farsight couldn't understand, so the session was closed for safety. (\(m))"
        case .serverRefused(let reason):
            // Server text: sanitized, shortened and attributed, never shown as Farsight's own.
            let r = ServerText.sanitize(reason, limit: 120)
            return r.isEmpty ? "\(name) refused the connection." : "\(name) refused the connection. Message from \(name): “\(r)”"
        default:
            return rfb.localizedDescription
        }
    }
}

/// Cleans text that came from a server before it is shown anywhere.
public enum ServerText {
    /// Strips control and bidi-override characters, collapses whitespace, and truncates.
    public static func sanitize(_ raw: String, limit: Int) -> String {
        // Written as plain loops: long chained closures here time out older type checkers.
        var scalars = String.UnicodeScalarView()
        for u in raw.unicodeScalars {
            if CharacterSet.newlines.contains(u) || u == "\t" {
                scalars.append(" ")
            } else if !isHidden(u) {
                scalars.append(u)
            }
        }
        let words = String(scalars).split(separator: " ", omittingEmptySubsequences: true)
        let cleaned = words.joined(separator: " ")
        if cleaned.count <= limit { return cleaned }
        return String(cleaned.prefix(limit)) + "…"
    }

    /// Control characters and bidirectional overrides/isolates/marks.
    private static func isHidden(_ u: Unicode.Scalar) -> Bool {
        if CharacterSet.controlCharacters.contains(u) { return true }
        switch u.value {
        case 0x202A...0x202E, 0x2066...0x2069, 0x200E, 0x200F, 0x061C: return true
        default: return false
        }
    }
}

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
