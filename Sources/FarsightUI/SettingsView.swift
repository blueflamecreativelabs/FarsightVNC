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

    public init() {}

    public var body: some View {
        Form {
            Section {
                Picker("Storage", selection: $storage) {
                    Text("iCloud").tag(LibraryStorage.iCloud.rawValue)
                    Text("On This Device").tag(LibraryStorage.local.rawValue)
                }
            } header: { Text("Library") } footer: {
                Text("iCloud syncs your saved screens across devices. Passwords and SSH keys always stay in the Keychain (synced with iCloud Keychain when iCloud is selected). Takes effect after relaunch.")
            }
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
            Section {
                ForEach(keyNames, id: \.self) { name in
                    HStack {
                        Label(name, systemImage: "key")
                        Spacer()
                        Button(role: .destructive) {
                            try? model.credentials.setSSHKey(nil, named: name)
                            reloadKeys()
                        } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("Key name", text: $keyName)
                    Button("Import Private Key…") { importingKey = true }.disabled(keyName.isEmpty)
                }
            } header: { Text("SSH Keys") } footer: {
                Text("Keys are stored in the Keychain and referenced by name from screens and ssh:// links (?ssh-key=name).")
            }
            Section("Backup") {
                Button("Export Library…") { exporting = true }
                Button("Import Library…") { importingLibrary = true }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .formStyle(.grouped)
        .onAppear(perform: reloadKeys)
        .fileImporter(isPresented: $importingKey, allowedContentTypes: [.data, .text, .item]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                try? model.credentials.setSSHKey(data, named: keyName)
                keyName = ""
                reloadKeys()
            }
        }
        .fileExporter(isPresented: $exporting, document: LibraryDocument(data: (try? model.library.exportJSON()) ?? Data()),
                      contentType: .json, defaultFilename: "Farsight Library") { _ in }
        .fileImporter(isPresented: $importingLibrary, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let n = try model.library.importJSON(Data(contentsOf: url))
                message = "Imported \(n) screen\(n == 1 ? "" : "s")."
            } catch { message = "Import failed: \(error.localizedDescription)" }
        }
        #if os(macOS)
        .frame(width: 520, height: 560)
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
