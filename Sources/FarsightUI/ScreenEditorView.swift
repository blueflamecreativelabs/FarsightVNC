// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import FarsightCore
import FarsightRFB

/// Create or edit a saved computer. Essentials first; everything else under "Advanced".
struct ScreenEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var screen: SavedScreen
    @State private var password = ""
    @State private var passwordEdited = false
    @State private var sshPassword = ""
    @State private var sshPasswordEdited = false
    @State private var tagText = ""
    @State private var showAdvanced = false
    @State private var isNew = true

    private var hostIsValid: Bool {
        let h = screen.host.trimmingCharacters(in: .whitespaces)
        return h.isEmpty ? screen.bonjourName != nil : SSHValidation.isValidHost(h)
    }
    private var macIsValid: Bool { screen.wakeOnLANAddress.isEmpty || WakeOnLAN.parseMAC(screen.wakeOnLANAddress) != nil }
    private var sshIsValid: Bool {
        !screen.ssh.enabled || (SSHValidation.isValidUsername(screen.ssh.username)
                                && (screen.ssh.host.isEmpty || SSHValidation.isValidHost(screen.ssh.host)))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $screen.name, prompt: Text("Studio Mac"))
                    if let bonjour = screen.bonjourName, screen.host.isEmpty {
                        LabeledContent("Address") { Text("\(bonjour) (found nearby)").foregroundStyle(.secondary) }
                    } else {
                        TextField("Address", text: $screen.host, prompt: Text(verbatim: "192.168.1.20 or studio.local"))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                        if !screen.host.isEmpty && !hostIsValid {
                            FieldHint("Enter a host name or IP address.")
                        }
                    }
                    Picker("Platform", selection: Binding(get: { screen.platform }, set: { setPlatform($0) })) {
                        ForEach(RemotePlatform.allCases) { Label($0.displayName, systemImage: $0.symbolName).tag($0) }
                    }
                } header: { Text("Computer") } footer: {
                    if isNew && screen.host.isEmpty && screen.bonjourName == nil { Text("Enter an address to continue.") }
                }

                Section {
                    Picker("Sign in with", selection: $screen.authMethod) {
                        ForEach(AuthMethod.allCases) { Text($0.displayName).tag($0) }
                    }
                    Text(screen.authMethod == .macUser
                         ? "Use the name and password you log in to that Mac with."
                         : "Use the separate password set in Screen Sharing's Computer Settings, or on the VNC server.")
                        .font(.caption).foregroundStyle(.secondary)
                    if screen.authMethod == .macUser {
                        TextField("Account name", text: $screen.username).autocorrectionDisabled().textContentType(.username)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    if screen.authMethod != .none {
                        SecureField("Password", text: $password, prompt: Text("Saved in your Keychain")).textContentType(.password)
                            .onChange(of: password) { passwordEdited = true }
                    }
                } header: { Text("Sign In") } footer: {
                    Text(screen.authMethod == .none
                         ? "Only use no authentication for computers on a network you trust."
                         : "Leave the password empty to be asked each time. Farsight only signs in with the method chosen here, so a server can't trick it into a weaker one.")
                }

                #if os(macOS)
                Section {
                    Toggle("Connect through SSH", isOn: $screen.ssh.enabled)
                    if screen.ssh.enabled {
                        TextField("SSH host", text: $screen.ssh.host, prompt: Text("Same as the address above"))
                        TextField("SSH port", value: $screen.ssh.port, format: .number.grouping(.never))
                        TextField("SSH user", text: $screen.ssh.username)
                        Picker("Authenticate with", selection: $screen.ssh.usePassword) {
                            Text("Key or ssh-agent").tag(false)
                            Text("Password").tag(true)
                        }
                        if screen.ssh.usePassword {
                            SecureField("SSH password", text: $sshPassword, prompt: Text("Saved in your Keychain")).textContentType(.password)
                                .onChange(of: sshPassword) { sshPasswordEdited = true }
                        } else {
                            Picker("Key", selection: $screen.ssh.keyName) {
                                Text("ssh-agent / default").tag(String?.none)
                                ForEach(model.credentials.sshKeyNames(), id: \.self) { Text($0).tag(String?.some($0)) }
                            }
                        }
                        if !sshIsValid {
                            FieldHint("Check the SSH host and user name.")
                        }
                    }
                } header: { Text("Secure Connection") } footer: {
                    Text("Encrypts the session with SSH, for connecting over the internet. On a Mac, turn on Remote Login in System Settings › General › Sharing. Farsight asks you to confirm a server's identity the first time.")
                }
                #else
                if screen.ssh.enabled {
                    // Synced from a Mac: SSH tunnels aren't available here, so let the user
                    // see why it can't connect and choose to connect directly instead.
                    Section {
                        Toggle("Connect through SSH (Mac only)", isOn: $screen.ssh.enabled)
                    } header: { Text("Secure Connection") } footer: {
                        Text("This computer was set up on a Mac to connect through an SSH tunnel, which Farsight can't do on this device. Turn this off to connect directly, ideally over a VPN. Your Mac keeps its tunnel settings until you save this change.")
                    }
                }
                #endif

                Section {
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                        if screen.bonjourName == nil || !screen.host.isEmpty {
                            TextField("Port", value: $screen.port, format: .number.grouping(.never))
                        }
                        Picker("Group", selection: $screen.groupID) {
                            Text("None").tag(UUID?.none)
                            ForEach(model.library.groups) { Text($0.name).tag(UUID?.some($0.id)) }
                        }
                        TextField("Tags", text: $tagText, prompt: Text("Comma separated"))
                        Toggle("Favorite", isOn: $screen.isFavorite)

                        #if os(iOS) || os(visionOS)
                        Picker("Touch cursor", selection: $screen.cursorMode) {
                            Text("Touch").tag(CursorMode.touch)
                            Text("Trackpad").tag(CursorMode.trackpad)
                        }
                        #endif
                        Picker("⌘ key sends", selection: Binding(get: { screen.effectiveCommandKey }, set: { screen.commandKey = $0 })) {
                            Text("Command (Mac)").tag(CommandKeyMapping.meta)
                            Text("Windows / Super key").tag(CommandKeyMapping.superKey)
                        }
                        Toggle("Share clipboard", isOn: $screen.sharedClipboard)
                        Toggle("Observe only (no input)", isOn: $screen.viewOnly)
                        Toggle("Remember last display", isOn: $screen.rememberDisplay)
                        Toggle("Resize remote desktop to fit window", isOn: $screen.resizeRemoteToFit)

                        Picker("Image quality", selection: $screen.colorQuality) {
                            Text("Lossless").tag(ColorQuality.lossless)
                            Text("High").tag(ColorQuality.high)
                            Text("Balanced").tag(ColorQuality.balanced)
                            Text("Low (fastest)").tag(ColorQuality.low)
                        }
                        Picker("Reduce on slow links", selection: $screen.qualityMode) {
                            ForEach(QualityMode.allCases) { Text($0.displayName).tag($0) }
                        }

                        Picker("When disconnecting", selection: $screen.disconnectAction) {
                            ForEach(DisconnectAction.allCases) { Text($0.displayName).tag($0) }
                        }
                        TextField("Wake-on-LAN address", text: $screen.wakeOnLANAddress, prompt: Text(verbatim: "a4:83:e7:12:34:56"))
                            .autocorrectionDisabled()
                        if !macIsValid {
                            FieldHint("Enter a MAC address like a4:83:e7:12:34:56.")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? "Add Computer" : "Edit Computer")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if screen.name.isEmpty { screen.name = screen.host.isEmpty ? (screen.bonjourName ?? "") : screen.host }
                        screen.host = screen.host.trimmingCharacters(in: .whitespaces)
                        screen.tags = tagText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        model.save(screen, password: passwordEdited ? password : nil,
                                   sshPassword: sshPasswordEdited ? sshPassword : nil)
                        dismiss()
                    }
                    .disabled(!hostIsValid || !macIsValid || !sshIsValid)
                }
            }
            .onAppear {
                tagText = screen.tags.joined(separator: ", ")
                isNew = model.library.screen(id: screen.id) == nil
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }

    /// Changing the platform re-defaults the settings that depend on it.
    private func setPlatform(_ p: RemotePlatform) {
        let old = screen.platform
        screen.platform = p
        if screen.authMethod == old.defaultAuthMethod { screen.authMethod = p.defaultAuthMethod }
        if screen.commandKey == old.defaultCommandKey { screen.commandKey = nil }
    }
}

/// Connect to an address without saving it.
struct QuickConnectView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @FocusState private var focused: Bool
    let present: (RemoteSession) -> Void

    private var suggestions: [RecentConnection] {
        let q = address.lowercased()
        return model.library.recents.filter { q.isEmpty || $0.host.lowercased().contains(q) }.prefix(5).map { $0 }
    }

    static var quickConnectHint: String {
        #if os(macOS)
        "A host, host:port, vnc://user@host:port or ssh://user@host"
        #else
        "A host, host:port or vnc://user@host:port"
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Address", text: $address, prompt: Text(verbatim: "192.168.1.20 or vnc://host:5901"))
                        .labelsHidden()
                        .font(.title3)
                        .focused($focused)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .onSubmit(connect)
                } footer: {
                    Text(verbatim: Self.quickConnectHint)
                }
                if !suggestions.isEmpty {
                    Section("Recent") {
                        ForEach(suggestions) { r in
                            Button {
                                address = r.port == 5900 ? r.host : "\(r.host):\(r.port)"
                                connect()
                            } label: {
                                Label(r.port == 5900 ? r.host : "\(r.host):\(r.port)", systemImage: r.viaSSH ? "lock.shield" : "clock")
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Connect to Address")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect", action: connect).disabled(ConnectionURL.parseQuickConnect(address) == nil)
                }
            }
            .onAppear { focused = true }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 240)
        #endif
    }

    private func connect() {
        guard let parsed = ConnectionURL.parseQuickConnect(address) else { return }
        // Credentials typed into the URL (vnc://user:pass@host) are used, not discarded.
        let session = model.open(parsed)
        dismiss()
        present(session)
    }
}

/// Asked for when the server needs credentials we don't have (or rejected the saved ones).
struct CredentialPrompt: View {
    let host: String
    let needsUsername: Bool
    let message: String?
    let initialUsername: String
    let canRemember: Bool
    var title: String? = nil
    /// The VNC session itself isn't encrypted (no SSH tunnel): say so before a password is typed.
    var unencrypted = false
    let submit: (String?, String, Bool) -> Void
    let cancel: () -> Void
    @State private var username = ""
    @State private var password = ""
    @State private var remember = true
    @FocusState private var field: Field?
    enum Field { case user, password }

    @ScaledMetric(relativeTo: .largeTitle) private var iconSize: CGFloat = 40
    @State private var seeded = false

    var body: some View {
        ScrollIfNeeded { form }
    }

    private var form: some View {
        VStack(spacing: Space.m) {
            Image(systemName: "lock.desktopcomputer").font(.system(size: iconSize)).foregroundStyle(.secondary)
            Text(title ?? (needsUsername ? "Enter the name and password of an account on \(host)" : "Enter the VNC password for \(host)"))
                .font(.headline).multilineTextAlignment(.center)
            if let message { Callout(.danger, icon: "exclamationmark.triangle.fill", message) }
            if unencrypted { UnencryptedNotice() }
            if needsUsername {
                TextField("Account name", text: $username).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                    .textContentType(.username)
                    .focused($field, equals: .user).onSubmit { field = .password }
            }
            SecureField("Password", text: $password).textFieldStyle(.roundedBorder).textContentType(.password)
                .focused($field, equals: .password).onSubmit(go)
            if canRemember { Toggle("Remember in Keychain", isOn: $remember) }
            HStack {
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button("Connect", action: go).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(password.isEmpty)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: Size.promptMax)
        .onAppear {
            // ScrollIfNeeded can re-create this form (rotation, Dynamic Type): only seed once.
            guard !seeded else { return }
            seeded = true
            username = initialUsername
            field = needsUsername && initialUsername.isEmpty ? .user : .password
        }
    }

    private func go() { submit(needsUsername ? username : nil, password, remember && canRemember) }
}

/// Explains that a session without an SSH tunnel can be watched or impersonated on the network.
struct UnencryptedNotice: View {
    var body: some View {
        Callout(.warning, icon: "lock.open.trianglebadge.exclamationmark", Self.text)
    }

    /// What to do differs by platform: SSH tunnels exist only in Farsight for Mac.
    static var text: String {
        #if os(macOS)
        "This connection isn't encrypted, and this computer isn't on your local network. Someone along the way could watch the screen, or pose as this computer to capture your password. Turn on an SSH tunnel in this computer's settings, or use a VPN."
        #else
        "This connection isn't encrypted, and this computer isn't on your local network. Someone along the way could watch the screen, or pose as this computer to capture your password. Connect through a VPN such as Tailscale or WireGuard."
        #endif
    }
}

/// First contact with an SSH server: show its fingerprints before trusting it.
struct HostKeyApprovalView: View {
    let prompt: HostKeyPrompt
    let approve: () -> Void
    let cancel: () -> Void

    var body: some View {
        ScrollIfNeeded { content }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            Label("Verify \(prompt.host)", systemImage: "key.viewfinder").font(.headline)
            Text("Farsight hasn't connected to this SSH server before. Compare the fingerprint with the one shown on the server (run `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` there) before trusting it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Space.xs) {
                ForEach(prompt.fingerprints, id: \.self) { f in
                    Text(verbatim: f).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            .padding(Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: Radius.sm, style: .continuous))
            HStack {
                Spacer()
                // Return must never trust a key: Cancel is the default, trusting takes a click.
                Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.defaultAction)
                    .background(EscapeKey(action: cancel))
                Button("Trust and Connect", action: approve).buttonStyle(.bordered)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: Size.wideSheetMax)
    }
}

/// An inline form hint: one size, colour and symbol for every field-level warning.
struct FieldHint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption).foregroundStyle(Color.warningText)
    }
}

/// Makes Esc trigger `action` too, for dialogs whose visible Cancel button owns Return.
struct EscapeKey: View {
    let action: () -> Void
    var body: some View {
        Button("", action: action).keyboardShortcut(.cancelAction)
            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true).allowsHitTesting(false)
    }
}
