// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import FarsightCore
import FarsightRFB

/// Create or edit a saved screen: Connection, Authentication, SSH, Controls, Quality, Security.
struct ScreenEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var screen: SavedScreen
    @State private var password = ""
    @State private var passwordEdited = false
    @State private var tagText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    TextField("Name", text: $screen.name)
                    TextField("Host or IP address", text: $screen.host)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    TextField("Port", value: $screen.port, format: .number.grouping(.never))
                    Picker("Platform", selection: $screen.platform) {
                        ForEach(RemotePlatform.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("Group", selection: $screen.groupID) {
                        Text("None").tag(UUID?.none)
                        ForEach(model.library.groups) { Text($0.name).tag(UUID?.some($0.id)) }
                    }
                    TextField("Tags (comma separated)", text: $tagText)
                    Toggle("Favorite", isOn: $screen.isFavorite)
                }
                Section {
                    Picker("Method", selection: $screen.authMethod) {
                        ForEach(AuthMethod.allCases) { Text($0.displayName).tag($0) }
                    }
                    if screen.authMethod == .macUser {
                        TextField("Username", text: $screen.username).autocorrectionDisabled()
                    }
                    if screen.authMethod != .none {
                        SecureField("Password (saved in Keychain)", text: $password)
                            .onChange(of: password) { passwordEdited = true }
                    }
                } header: { Text("Authentication") } footer: {
                    Text("Leave the password empty to be asked each time you connect.")
                }
                Section {
                    Toggle("Connect through SSH tunnel", isOn: $screen.ssh.enabled)
                    if screen.ssh.enabled {
                        TextField("SSH host (defaults to the host above)", text: $screen.ssh.host)
                        TextField("SSH port", value: $screen.ssh.port, format: .number.grouping(.never))
                        TextField("SSH username", text: $screen.ssh.username)
                        Picker("Key", selection: $screen.ssh.keyName) {
                            Text("ssh-agent / default").tag(String?.none)
                            ForEach(model.credentials.sshKeyNames(), id: \.self) { Text($0).tag(String?.some($0)) }
                        }
                    }
                } header: { Text("Secure Connection") } footer: {
                    Text("Encrypts the session with SSH. On a Mac, enable Remote Login in System Settings › General › Sharing.")
                }
                Section("Controls") {
                    Picker("Touch cursor mode", selection: $screen.cursorMode) {
                        Text("Touch").tag(CursorMode.touch)
                        Text("Trackpad").tag(CursorMode.trackpad)
                    }
                    Picker("Command key sends", selection: Binding(get: { screen.effectiveCommandKey }, set: { screen.commandKey = $0 })) {
                        Text("Meta (Mac servers)").tag(CommandKeyMapping.meta)
                        Text("Super / Windows key").tag(CommandKeyMapping.superKey)
                    }
                    Toggle("Use shared clipboard", isOn: $screen.sharedClipboard)
                    Toggle("Observe only (no input)", isOn: $screen.viewOnly)
                    Toggle("Remember last display", isOn: $screen.rememberDisplay)
                    Toggle("Resize remote desktop to fit window", isOn: $screen.resizeRemoteToFit)
                }
                Section {
                    Picker("Reduce quality", selection: $screen.qualityMode) {
                        ForEach(QualityMode.allCases) { Text($0.displayName).tag($0) }
                    }
                    Picker("Image quality", selection: $screen.colorQuality) {
                        Text("Lossless").tag(ColorQuality.lossless)
                        Text("High").tag(ColorQuality.high)
                        Text("Balanced").tag(ColorQuality.balanced)
                        Text("Low (fastest)").tag(ColorQuality.low)
                    }
                } header: { Text("Quality") } footer: {
                    Text("Reduced quality uses stronger JPEG and zlib compression to stay responsive on slow links.")
                }
                Section("Security & Power") {
                    Picker("When disconnecting", selection: $screen.disconnectAction) {
                        ForEach(DisconnectAction.allCases) { Text($0.displayName).tag($0) }
                    }
                    TextField("Wake-on-LAN MAC address", text: $screen.wakeOnLANAddress).autocorrectionDisabled()
                }
            }
            .formStyle(.grouped)
            .navigationTitle(screen.name.isEmpty ? "New Screen" : screen.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if screen.name.isEmpty { screen.name = screen.host }
                        screen.tags = tagText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        model.save(screen, password: passwordEdited ? password : nil)
                        dismiss()
                    }
                    .disabled(screen.host.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { tagText = screen.tags.joined(separator: ", ") }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }
}

/// Connect to an address without saving it.
struct QuickConnectView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    let present: (RemoteSession) -> Void

    var body: some View {
        NavigationStack {
            Form {
                TextField("Address", text: $address, prompt: Text(verbatim: "192.168.1.20 or vnc://host:5901"))
                    .labelsHidden()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .onSubmit(connect)
                Text(verbatim: "Accepts host, host:port, vnc://user@host:port or ssh://user@host")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .navigationTitle("Quick Connect")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: connect).disabled(ConnectionURL.parseQuickConnect(address) == nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 180)
        #endif
    }

    private func connect() {
        guard let parsed = ConnectionURL.parseQuickConnect(address) else { return }
        let (session, _) = model.open(parsed)
        dismiss()
        present(session)
    }
}

/// Asked for when the server needs credentials we don't have (or rejected the saved ones).
struct CredentialPrompt: View {
    let needsUsername: Bool
    let message: String?
    let initialUsername: String
    let canRemember: Bool
    let submit: (String?, String, Bool) -> Void
    let cancel: () -> Void
    @State private var username = ""
    @State private var password = ""
    @State private var remember = true

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.desktopcomputer").font(.system(size: 40)).foregroundStyle(.secondary)
            Text(needsUsername ? "Sign in to the remote computer" : "Enter the VNC password").font(.headline)
            if let message { Text(message).font(.callout).foregroundStyle(.red) }
            if needsUsername { TextField("Username", text: $username).textFieldStyle(.roundedBorder).autocorrectionDisabled() }
            SecureField("Password", text: $password).textFieldStyle(.roundedBorder).onSubmit(go)
            if canRemember { Toggle("Remember in Keychain", isOn: $remember) }
            HStack {
                Button("Cancel", role: .cancel, action: cancel)
                Button("Connect", action: go).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(maxWidth: 360)
        .onAppear { username = initialUsername }
    }

    private func go() { submit(needsUsername ? username : nil, password, remember && canRemember) }
}
