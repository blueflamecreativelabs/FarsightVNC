// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import FarsightCore
import FarsightRFB
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// A live remote desktop: connection progress, credential prompt, the display and its toolbar.
public struct SessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let session: RemoteSession
    let initialCredentials: (String?, String?)
    @State private var started = false
    @State private var clipboard = ClipboardBridge()
    @State private var showStats = false
    @AppStorage(SettingsKey.showShortcutBar) private var showShortcutBar = true

    public init(session: RemoteSession, initialCredentials: (String?, String?) = (nil, nil)) {
        self.session = session
        self.initialCredentials = initialCredentials
    }

    public var body: some View {
        content
            .navigationTitle(session.title)
            .toolbar { toolbar }
            .focusedSceneValue(\.activeSession, session)
            .task {
                guard !started else { return }
                started = true
                clipboard.attach(to: session)
                await session.connect(username: initialCredentials.0, password: initialCredentials.1)
            }
            .onDisappear {
                clipboard.detach()
                Task { await model.close(session.id) }
            }
    }

    @ViewBuilder private var content: some View {
        switch session.state {
        case .idle, .connecting:
            VStack(spacing: 12) {
                ProgressView()
                if case .connecting(let m) = session.state { Text(m).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .needsCredentials(let needsUser, let message):
            CredentialPrompt(needsUsername: needsUser, message: message, initialUsername: session.screen.username,
                             canRemember: model.library.screen(id: session.screen.id) != nil,
                             submit: { user, pass, remember in
                                 Task { await session.connect(username: user, password: pass, remember: remember) }
                             }, cancel: { dismiss() })
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .disconnected(let message):
            ContentUnavailableView {
                Label("Disconnected", systemImage: "bolt.horizontal.circle")
            } description: {
                Text(message ?? "The session ended.")
            } actions: {
                Button("Reconnect") { Task { await session.connect() } }
            }
        case .connected:
            ZStack(alignment: .topTrailing) {
                VStack(spacing: 0) {
                    RemoteDisplay(session: session)
                    #if os(iOS) || os(visionOS)
                    if showShortcutBar { ShortcutBar(session: session) }
                    #endif
                }
                if showStats { StatsOverlay(session: session).padding(8) }
                if let status = session.transferStatus {
                    HStack {
                        Image(systemName: "arrow.up.doc")
                        Text(status).lineLimit(2)
                        Button { session.clearTransferStatus() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                    }
                    .font(.callout).padding(10)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
                if session.viewOnly {
                    Label("Observing", systemImage: "eye").font(.caption.bold()).padding(6)
                        .background(.thinMaterial, in: Capsule()).padding(8)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
            .background(Color.black)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            if session.displays.count > 1 {
                Menu {
                    Picker("Display", selection: Binding(get: { session.selectedDisplay }, set: { session.selectDisplay($0) })) {
                        Text("All Displays").tag(0)
                        ForEach(Array(session.displays.enumerated()), id: \.offset) { i, d in
                            Text("Display \(i + 1) (\(d.frame.width)×\(d.frame.height))").tag(i + 1)
                        }
                    }
                } label: { Label("Displays", systemImage: "rectangle.on.rectangle") }
            }
            Menu {
                Toggle("Use Shared Clipboard", isOn: Binding(get: { session.sharedClipboard }, set: { session.sharedClipboard = $0 }))
                Button("Send Clipboard") { clipboard.sendNow() }
                Button("Get Clipboard") { clipboard.receiveNow() }.disabled(clipboard.lastRemote == nil)
            } label: { Label("Clipboard", systemImage: "doc.on.clipboard") }
            Menu {
                ForEach(RemoteShortcut.defaults(for: session.screen.platform)) { s in
                    Button(s.title) { session.send(s) }
                }
            } label: { Label("Shortcuts", systemImage: "command") }
            Menu {
                Picker("Quality", selection: Binding(get: { session.colorQuality }, set: { session.colorQuality = $0 })) {
                    Text("Lossless").tag(ColorQuality.lossless)
                    Text("High").tag(ColorQuality.high)
                    Text("Balanced").tag(ColorQuality.balanced)
                    Text("Low").tag(ColorQuality.low)
                }
                Toggle("Show Statistics", isOn: $showStats)
                Button("Refresh Screen") { session.refresh() }
            } label: { Label("Quality", systemImage: "dial.medium") }
            Toggle(isOn: Binding(get: { session.viewOnly }, set: { session.viewOnly = $0 })) {
                Label("Observe", systemImage: session.viewOnly ? "eye.fill" : "eye")
            }
            Button(role: .destructive) {
                Task { await session.disconnect(); dismiss() }
            } label: { Label("Disconnect", systemImage: "xmark.circle") }
        }
    }
}

struct StatsOverlay: View {
    let session: RemoteSession
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let info = session.info {
                Text("\(info.width)×\(info.height) · RFB \(info.protocolVersion)")
            }
            Text("Updates: \(session.statistics.framebufferUpdates)")
            Text(String(format: "Received: %.1f MB", Double(session.statistics.bytesReceived) / 1_048_576))
            let top = session.statistics.rectangles.sorted { $0.value > $1.value }.prefix(3)
            Text(top.map { "\($0.key): \($0.value)" }.joined(separator: " · "))
        }
        .font(.caption.monospaced())
        .padding(8)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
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
            Menu("Send Shortcut") {
                ForEach(RemoteShortcut.defaults(for: session?.screen.platform ?? .mac)) { s in
                    Button(s.title) { session?.send(s) }
                }
            }
        }
    }
}
