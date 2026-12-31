// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import FarsightCore
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// App settings: storage/sync, touch defaults, SSH key manager, library import/export.
public struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(SettingsKey.storage) private var storage = LibraryStorage.local.rawValue
    @AppStorage(SettingsKey.cursorMode) private var cursorMode = CursorMode.touch.rawValue
    @AppStorage(SettingsKey.trackpadSpeed) private var trackpadSpeed = 1.6
    @AppStorage(SettingsKey.showShortcutBar) private var showShortcutBar = true
    @State private var importingKey = false
    @State private var keyName = ""
    @State private var keyNames: [String] = []
    @State private var exporting = false
    @State private var importingLibrary = false
    @State private var message: String?
    @State private var keyPendingDeletion: String?
    @AppStorage(SettingsKey.showPreviews) private var showPreviews = true
    @AppStorage(SettingsKey.confirmDisconnect) private var confirmDisconnect = true
    @AppStorage(SettingsKey.requireBiometrics) private var requireBiometrics = false
    @Environment(\.dismiss) private var dismiss

    public init() {}

    private static var biometricsFooter: String {
        "With \(SavedPasswordLock.biometryName ?? "the device password") required, Farsight asks before it uses a password saved in the Keychain. Reconnecting within a session doesn't ask again."
    }

    /// Turning the lock off needs the same approval, so it can't be switched off by someone
    /// who only has your unlocked computer.
    private func setRequireBiometrics(_ on: Bool) {
        guard !on else { requireBiometrics = true; return }
        Task {
            if await SavedPasswordLock.authorize(reason: "stop requiring approval for saved passwords", allowReuse: false) {
                requireBiometrics = false
            }
        }
    }

    public var body: some View {
        Form {
            Section {
                Picker("Storage", selection: $storage) {
                    Text("iCloud").tag(LibraryStorage.iCloud.rawValue)
                    Text("On This Device").tag(LibraryStorage.local.rawValue)
                }
                if storage != model.requestedStorage.rawValue {
                    Callout(.info, icon: "arrow.clockwise",
                            "Farsight switches storage the next time it opens. Your computers aren't moved automatically: export them from the current library first if you want them in the new one.") {
                        #if os(macOS)
                        Button("Quit Farsight") { NSApplication.shared.terminate(nil) }
                        #endif
                    }
                }
            } header: { Text("Library") } footer: {
                Text(model.storageNotice ?? Self.storageFooter)
            }
            Section {
                Toggle("Show screen previews in the library", isOn: $showPreviews)
                    .onChange(of: showPreviews) { _, on in if !on { ThumbnailStore.shared.removeAll() } }
                Toggle("Ask before disconnecting", isOn: $confirmDisconnect)
                if SavedPasswordLock.isAvailable {
                    Toggle("Require \(SavedPasswordLock.biometryName ?? "your device password") to use saved passwords",
                           isOn: Binding(get: { requireBiometrics }, set: { on in setRequireBiometrics(on) }))
                }
            } header: { Text("Privacy & Sessions") } footer: {
                Text("Previews are the last screen you saw, kept on this device only. Turning them off deletes them."
                     + (SavedPasswordLock.isAvailable ? " " + Self.biometricsFooter : ""))
            }
            #if !os(macOS)
            Section("Touch & Keyboard") {
                Picker("Default cursor mode", selection: $cursorMode) {
                    Text("Touch").tag(CursorMode.touch.rawValue)
                    Text("Trackpad").tag(CursorMode.trackpad.rawValue)
                }
                LabeledContent("Trackpad speed") {
                    Slider(value: $trackpadSpeed, in: 0.5...4)
                }
                Toggle("Show shortcut bar", isOn: $showShortcutBar)
            }
            #endif
            #if os(macOS)
            // SSH tunnels and file transfer run on the Mac only.
            Section {
                ForEach(keyNames, id: \.self) { name in
                    HStack {
                        Label(name, systemImage: "key")
                        Spacer()
                        Button(role: .destructive) { keyPendingDeletion = name } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete key \(name)")
                    }
                }
                HStack {
                    TextField("Key name", text: $keyName)
                    Button("Import Private Key…") { importingKey = true }.disabled(keyName.isEmpty)
                }
            } header: { Text("SSH Keys") } footer: {
                Text("Keys are stored in this device's Keychain and chosen by name in each computer's settings.")
            }
            #endif
            Section("Backup") {
                Button("Export Library…") { exporting = true }
                Button("Import Library…") { importingLibrary = true }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        #if !os(macOS)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        #endif
        .onAppear(perform: reloadKeys)
        .confirmationDialog("Delete the key “\(keyPendingDeletion ?? "")”?", isPresented: Binding(get: { keyPendingDeletion != nil }, set: { if !$0 { keyPendingDeletion = nil } })) {
            Button("Delete Key", role: .destructive) {
                if let name = keyPendingDeletion {
                    do { try model.credentials.setSSHKey(nil, named: name) } catch { message = error.localizedDescription }
                }
                keyPendingDeletion = nil
                reloadKeys()
            }
        } message: { Text("Computers that use it will fall back to ssh-agent. This can't be undone.") }
        .fileImporter(isPresented: $importingKey, allowedContentTypes: [.data, .text, .item]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                try model.credentials.setSSHKey(Data(contentsOf: url), named: keyName)
                keyName = ""
                reloadKeys()
            } catch { message = "Couldn't import the key: \(error.localizedDescription)" }
        }
        .fileExporter(isPresented: $exporting, document: LibraryDocument(data: (try? model.library.exportJSON()) ?? Data()),
                      contentType: .json, defaultFilename: "Farsight Library") { _ in }
        .fileImporter(isPresented: $importingLibrary, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let n = try model.library.importJSON(Data(contentsOf: url))
                message = "Imported \(n) computer\(n == 1 ? "" : "s")."
            } catch { message = "Import failed: \(error.localizedDescription)" }
        }
        #if os(macOS)
        .frame(width: 520, height: 560)
        #endif
    }

    private static var storageFooter: String {
        #if os(macOS)
        "iCloud syncs your saved computers across devices. Passwords stay in the Keychain (synced with iCloud Keychain when iCloud is selected); SSH keys never leave this Mac."
        #else
        "iCloud syncs your saved computers across devices. Passwords stay in the Keychain (synced with iCloud Keychain when iCloud is selected)."
        #endif
    }

    private func reloadKeys() { keyNames = model.credentials.sshKeyNames() }
}

struct LibraryDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
