// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import FarsightCore
import FarsightRFB
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// A live remote desktop: connection progress, prompts, the display and its toolbar.
public struct SessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.openWindow) private var openWindow
    @State private var choosingUploads = false
    #endif
    #if os(iOS) || os(visionOS)
    @AppStorage("hasSeenTouchGestures") private var hasSeenTouchGestures = false
    @State private var showingGestures = false
    #endif
    let session: RemoteSession
    @State private var started = false
    @State private var clipboard: ClipboardBridge?
    @State private var showStats = false
    @State private var dismissedUnencryptedHUD = false
    @State private var explainingUnencrypted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmingDisconnect = false
    /// Set once Disconnect is confirmed, so the window closing afterwards doesn't ask again.
    @State private var closing = false
    /// macOS: send every shortcut (⌘H, ⌘M, ⌘W…) to the remote computer.
    @State private var captureKeyboard = false
    @AppStorage(SettingsKey.showShortcutBar) private var showShortcutBar = true
    @AppStorage(SettingsKey.confirmDisconnect) private var confirmDisconnect = true

    public init(session: RemoteSession) {
        self.session = session
    }

    public var body: some View {
        content
            .motion(Motion.rise, value: stateKind)
            .background(Color.stage.opacity(stateKind == 1 ? 0 : 1))
            .navigationTitle(session.title)
            .toolbar { if session.isConnected { toolbar } }
            .focusedSceneValue(\.activeSession, session)
            .task {
                guard !started else { return }
                started = true
                let bridge = ClipboardBridge()
                bridge.attach(to: session)
                bridge.setActive(isFrontmost)
                clipboard = bridge
                await session.connect()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { session.checkConnection() }
                clipboard?.setActive(isFrontmost)
            }
            #if os(macOS)
            .onChange(of: controlActiveState) { _, _ in clipboard?.setActive(isFrontmost) }
            #endif
            .onDisappear {
                clipboard?.detach()
                saveThumbnail()
                Task { await model.close(session.id) }
            }
            .confirmationDialog("Disconnect from \(session.title)?", isPresented: $confirmingDisconnect) {
                Button("Disconnect", role: .destructive) { disconnectNow() }
            } message: {
                if session.screen.disconnectAction != .nothing {
                    Text("The remote computer will \(session.screen.disconnectAction == .lockScreen ? "lock its screen" : "log out").")
                }
            }
            #if os(macOS)
            .fileImporter(isPresented: $choosingUploads, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result, !urls.isEmpty { Task { await session.upload(files: urls) } }
            }
            #else
            .sheet(isPresented: $showingGestures) { TouchGesturesView() }
            .onChange(of: session.isConnected) { _, connected in
                // Teach the gestures once, the first time a touch user reaches a remote screen.
                if connected && !hasSeenTouchGestures { hasSeenTouchGestures = true; showingGestures = true }
            }
            #endif
            #if os(iOS)
            .persistentSystemOverlays(session.isConnected ? .hidden : .automatic)
            .defersSystemGestures(on: session.isConnected ? .all : [])
            #endif
    }

    /// Clipboard sync runs only while this session is what the user is looking at.
    private var isFrontmost: Bool {
        #if os(macOS)
        return controlActiveState == .key && scenePhase != .background
        #else
        return scenePhase == .active
        #endif
    }

    @ViewBuilder private var content: some View {
        switch session.state {
        case .idle, .connecting:
            VStack(spacing: Space.l) {
                RisingMark(size: 56)
                if case .connecting(let m) = session.state {
                    Text(m).font(Typo.stageBody).foregroundStyle(Color.onStageSecondary).multilineTextAlignment(.center)
                }
                // The rising mark is the progress cue; with Reduce Motion it's still, so show
                // a conventional indicator instead.
                if reduceMotion { ProgressView().tint(Color.onStage) }
                Button("Cancel") { session.cancel(); dismiss() }
                    .buttonStyle(.bordered).tint(Color.onStage)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(Space.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.stage)
        case .needsCredentials(let needsUser, let message):
            CredentialPrompt(host: session.target.displayName, needsUsername: needsUser, message: message,
                             initialUsername: session.screen.username, canRemember: session.target.isSaved,
                             unencrypted: session.isUnencryptedRemote,
                             submit: { user, pass, remember in
                                 Task { await session.connect(username: user, password: pass, remember: remember) }
                             }, cancel: { dismiss() })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .needsSSHPassword(let message):
            CredentialPrompt(host: session.screen.ssh.host.isEmpty ? session.screen.host : session.screen.ssh.host,
                             needsUsername: false, message: message, initialUsername: "",
                             canRemember: session.target.isSaved,
                             title: "Enter the SSH password for \(session.screen.ssh.username.isEmpty ? "" : session.screen.ssh.username + "@")\(session.screen.ssh.host.isEmpty ? session.screen.host : session.screen.ssh.host)",
                             submit: { _, pass, remember in
                                 Task { await session.provideSSHPassword(pass, remember: remember) }
                             }, cancel: { dismiss() })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .needsHostKeyApproval(let prompt):
            HostKeyApprovalView(prompt: prompt,
                                approve: { Task { await session.approveHostKey(prompt) } },
                                cancel: { dismiss() })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .disconnected(let message):
            // Stays on the stage (no jump to a white window) with the brand mark set.
            ScrollIfNeeded {
                VStack(spacing: Space.l) {
                    // The screen has set below the horizon; an error badge sits on its corner.
                    SetMark(size: 56, showsError: message != nil)
                    Text(disconnectedTitle(message)).font(Typo.stageTitle).foregroundStyle(Color.onStage)
                    Text(message ?? "You disconnected from \(session.title).")
                        .font(Typo.stageBody).foregroundStyle(Color.onStageSecondary).multilineTextAlignment(.center)
                        .frame(maxWidth: Size.promptMax)
                    HStack(spacing: Space.m) {
                        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                        if case .saved(let s) = session.target {
                            Button("Edit Computer…") {
                                #if os(macOS)
                                // Bring the library forward first: the editor opens there.
                                openWindow(id: "library")
                                #endif
                                model.edit(model.library.screen(id: s.id) ?? s)
                                dismiss()
                            }
                        }
                        Button("Reconnect") { Task { await session.connect() } }
                            .buttonStyle(.borderedProminent).tint(Color.horizon).foregroundStyle(Color.stage)
                            .keyboardShortcut(.defaultAction)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(Space.xl)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.stage)
            .environment(\.colorScheme, .dark)
        case .connected:
            VStack(spacing: 0) {
                RemoteDisplay(session: session, captureKeyboard: $captureKeyboard,
                              onCloseRequest: { requestDisconnect() })
                    .accessibilityLabel("Remote screen of \(session.title)")
                #if os(iOS) || os(visionOS)
                if showShortcutBar { ShortcutBar(session: session, keyboardShown: $captureKeyboard) }
                #endif
            }
            .overlay(alignment: .top) { statusHUDs }
            .overlay(alignment: .topTrailing) {
                if showStats { StatsOverlay(session: session).padding(Space.s) }
            }
            .overlay {
                if session.viewOnly {
                    RoundedRectangle(cornerRadius: 0).strokeBorder(Color.zenith.opacity(0.7), lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
            .background(Color.stage)
            // The remote screen rises into view: felt, not watched (a short lift, no overshoot).
            .transition(reduceMotion ? .opacity
                        : .asymmetric(insertion: .modifier(active: RiseIn(progress: 0), identity: RiseIn(progress: 1)),
                                      removal: .opacity))
        }
    }

    private func disconnectedTitle(_ message: String?) -> String {
        guard message != nil else { return "Disconnected" }
        return session.hasConnected ? "Connection Lost" : "Couldn't Connect"
    }

    /// Changes only when the kind of screen changes, so the rise animates once per transition.
    private var stateKind: Int {
        switch session.state {
        case .idle, .connecting: return 0
        case .needsCredentials, .needsSSHPassword, .needsHostKeyApproval: return 1
        case .connected: return 2
        case .disconnected: return 3
        }
    }

    /// Transient status, stacked top-centre in one style.
    @ViewBuilder private var statusHUDs: some View {
        VStack(spacing: Space.s) {
            if session.viewOnly {
                HUDCapsule { Label("Observing: your input isn't sent", systemImage: "eye") }
            }
            if session.isUnencryptedRemote && !UnencryptedWarnings.isDismissed(session.screen.address) && !dismissedUnencryptedHUD {
                HUDCapsule {
                    Button { explainingUnencrypted = true } label: {
                        Label { Text("Not encrypted") } icon: {
                            Image(systemName: "lock.open").foregroundStyle(Color.warningText)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Explains the risk and how to protect this session")
                    .popover(isPresented: $explainingUnencrypted) {
                        VStack(alignment: .leading, spacing: Space.m) {
                            Text(UnencryptedNotice.text).fixedSize(horizontal: false, vertical: true)
                            Button("Don't Warn Again for \(session.target.displayName)") {
                                UnencryptedWarnings.dismiss(session.screen.address)
                                explainingUnencrypted = false
                                dismissedUnencryptedHUD = true
                            }
                        }
                        .padding(Space.l)
                        .frame(maxWidth: 360)
                        .presentationCompactAdaptation(.popover)
                    }
                    HUDDismissButton(label: "Hide for this session") { dismissedUnencryptedHUD = true }
                }
                .onAppear {
                    AccessibilityNotification.Announcement("This session is not encrypted.").post()
                }
            }
            if clipboard?.hasPendingRemote == true && session.sharedClipboard {
                HUDCapsule {
                    Label("Remote clipboard ready", systemImage: "doc.on.clipboard")
                    Button("Copy") { clipboard?.receiveNow() }
                        .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                    HUDDismissButton { clipboard?.discardPending() }
                }
            }
            #if os(macOS)
            if captureKeyboard {
                HUDCapsule {
                    Label("All shortcuts go to \(session.title)", systemImage: "keyboard")
                    Text("Press and let go of ⌃⌥⌘ to release").foregroundStyle(.secondary)
                }
            }
            #endif
            if let status = session.transferStatus {
                HUDCapsule {
                    Image(systemName: "arrow.up.doc")
                    Text(status).lineLimit(3)
                    HUDDismissButton { session.clearTransferStatus() }
                }
            }
        }
        .padding(.top, Space.s)
        .motion(Motion.overlay, value: session.viewOnly)
        .motion(Motion.overlay, value: captureKeyboard)
        .motion(Motion.overlay, value: dismissedUnencryptedHUD)
        .motion(Motion.overlay, value: session.transferStatus)
        .motion(Motion.overlay, value: clipboard?.hasPendingRemote)
    }

    /// Returns false when there is nothing to confirm (already disconnecting, or not
    /// connected), so a window close goes straight through.
    @discardableResult
    private func requestDisconnect() -> Bool {
        guard !closing, session.isConnected else { return false }
        // Locking or logging out the remote computer always asks, even with confirmation off:
        // a window-close click shouldn't be able to end someone's remote session unannounced.
        if confirmDisconnect || session.screen.disconnectAction != .nothing { confirmingDisconnect = true }
        else { disconnectNow() }
        return true
    }

    private func disconnectNow() {
        guard !closing else { return }
        closing = true
        saveThumbnail()
        Task { await session.disconnect(); dismiss() }
    }

    private func saveThumbnail() {
        #if canImport(CoreGraphics)
        if case .saved(let s) = session.target, let image = session.image { ThumbnailStore.shared.store(image, for: s.id) }
        #endif
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .secondaryAction) {
            if session.displays.count > 1 {
                Menu {
                    Picker("Display", selection: Binding(get: { session.selectedDisplay }, set: { session.selectDisplay($0) })) {
                        Text("All Displays").tag(0)
                        ForEach(Array(session.displays.enumerated()), id: \.offset) { i, d in
                            Text("Display \(i + 1) (\(d.frame.width)×\(d.frame.height))").tag(i + 1)
                        }
                    }
                } label: { Label("Displays", systemImage: "rectangle.on.rectangle") }
                .help("Choose which remote display to show")
            }
            Menu {
                Toggle("Share Clipboard", isOn: Binding(get: { session.sharedClipboard }, set: { on in
                    session.sharedClipboard = on
                    if !on { clipboard?.discardPending() }
                }))
                Button("Send My Clipboard") { clipboard?.sendNow() }.disabled(!session.sharedClipboard)
                Button("Get Remote Clipboard") { clipboard?.receiveNow() }
                    .disabled(!session.sharedClipboard || clipboard?.lastRemote == nil)
            } label: { Label("Clipboard", systemImage: "doc.on.clipboard") }
            .help("Clipboard sharing")
            Menu {
                ForEach(RemoteShortcut.defaults(for: session.screen.platform)) { s in
                    Button(s.title) { session.send(s) }
                }
                Divider()
                Picker("⌘ Key Sends", selection: Binding(get: { session.commandKey }, set: { session.commandKey = $0 })) {
                    Text("Command (Mac)").tag(CommandKeyMapping.meta)
                    Text("Windows / Super").tag(CommandKeyMapping.superKey)
                }
                #if os(macOS)
                Toggle("Send All Shortcuts to Remote", isOn: $captureKeyboard)
                #endif
            } label: { Label("Keyboard", systemImage: "command") }
            .help("Send shortcuts and choose how ⌘ is sent")
            Menu {
                Picker("Image Quality", selection: Binding(get: { session.colorQuality }, set: { session.colorQuality = $0 })) {
                    Text("Lossless").tag(ColorQuality.lossless)
                    Text("High").tag(ColorQuality.high)
                    Text("Balanced").tag(ColorQuality.balanced)
                    Text("Low (fastest)").tag(ColorQuality.low)
                }
                Toggle("Show Statistics", isOn: $showStats)
                Button("Refresh Screen") { session.refresh() }
            } label: { Label("Quality", systemImage: "gauge.with.dots.needle.67percent") }
            .help("Image quality and statistics")
            #if os(macOS)
            Button { choosingUploads = true } label: { Label("Upload Files…", systemImage: "arrow.up.doc") }
                .help("Copy files to the remote computer over SSH (or drop them on the screen)")
                .disabled(session.viewOnly)
            #else
            Button { showingGestures = true } label: { Label("Touch Gestures", systemImage: "hand.tap") }
                .help("How to click, scroll and use the keyboard")
            #endif
            #if os(iOS) || os(visionOS)
            Picker("Cursor", selection: Binding(get: { session.cursorMode }, set: { session.cursorMode = $0 })) {
                Label("Touch", systemImage: "hand.point.up.left").tag(CursorMode.touch)
                Label("Trackpad", systemImage: "rectangle.and.hand.point.up.left").tag(CursorMode.trackpad)
            }
            #endif
        }
        ToolbarItem(placement: .primaryAction) {
            Toggle(isOn: Binding(get: { session.viewOnly }, set: { session.viewOnly = $0 })) {
                Label("Observe", systemImage: session.viewOnly ? "eye.fill" : "eye")
            }
            .help("Observe mode: watch without sending input (⇧⌘O)")
        }
        ToolbarItem(placement: .primaryAction) {
            Button(role: .destructive) { requestDisconnect() } label: { Label("Disconnect", systemImage: "power") }
                .help("Disconnect")
        }
    }
}

struct StatsOverlay: View {
    let session: RemoteSession
    var body: some View {
        let st = session.statistics
        Grid(alignment: .leading, horizontalSpacing: Space.s, verticalSpacing: Space.xxs) {
            if let info = session.info {
                row("Desktop", "\(info.width)×\(info.height)")
                row("Protocol", "RFB \(info.protocolVersion) · \(info.securityType.displayName)")
            }
            row("Updates", st.framebufferUpdates.formatted())
            row("Received", Int64(st.bytesReceived).formatted(.byteCount(style: .file)))
            let top = st.rectangles.sorted { $0.value > $1.value }.prefix(3)
            if !top.isEmpty { row("Encodings", top.map { "\($0.key)" }.joined(separator: ", ")) }
        }
        .padding(Space.s)
        .hudBackground(in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).font(.caption2).foregroundStyle(.secondary)
            Text(v).font(.caption.monospacedDigit())
        }
    }
}

/// Focused session for menu commands (display selection, clipboard, disconnect).
public struct ActiveSessionKey: FocusedValueKey { public typealias Value = RemoteSession }
public extension FocusedValues {
    var activeSession: RemoteSession? {
        get { self[ActiveSessionKey.self] }
        set { self[ActiveSessionKey.self] = newValue }
    }
}

/// Menu commands for the focused session, including ⌃⇧0…9 display selection.
public struct SessionCommands: Commands {
    @FocusedValue(\.activeSession) private var session
    public init() {}
    public var body: some Commands {
        CommandMenu("Session") {
            Button("All Displays") { session?.selectDisplay(0) }
                .keyboardShortcut("0", modifiers: [.control, .shift])
            ForEach(1..<10) { n in
                Button("Display \(n)") { session?.selectDisplay(n) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: [.control, .shift])
                    .disabled((session?.displays.count ?? 0) < n)
            }
            Divider()
            Button("Toggle Observe Mode") { session?.viewOnly.toggle() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Refresh Screen") { session?.refresh() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Button("Send My Clipboard") { session?.onClipboardCommand?(.send) }
                .disabled(session?.isConnected != true || session?.sharedClipboard != true)
            Button("Get Remote Clipboard") { session?.onClipboardCommand?(.receive) }
                .disabled(session?.isConnected != true || session?.sharedClipboard != true)
            Divider()
            Menu("Send Shortcut") {
                ForEach(RemoteShortcut.defaults(for: session?.screen.platform ?? .mac)) { s in
                    Button(s.title) { session?.send(s) }
                }
            }
            .disabled(session?.isConnected != true)
        }
    }
}

/// Per-computer "Don't warn again" choices for the Not encrypted notice.
enum UnencryptedWarnings {
    private static let key = "dismissedUnencryptedWarnings"
    static func isDismissed(_ address: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(address.lowercased())
    }
    static func dismiss(_ address: String) {
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !list.contains(address.lowercased()) { list.append(address.lowercased()) }
        UserDefaults.standard.set(list, forKey: key)
    }
}
