// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation

public enum LibraryStorage: String, Codable, Sendable, CaseIterable {
    /// Stored in the app's iCloud Drive container and synced across devices.
    case iCloud
    /// Stored only on this device.
    case local
}

/// Serializable library contents. Credentials are never part of this — they live in the Keychain.
public struct LibrarySnapshot: Codable, Sendable, Equatable {
    public var version = 1
    public var screens: [SavedScreen] = []
    public var groups: [ScreenGroup] = []
    public var recents: [RecentConnection] = []
    public init() {}
}

/// The user's saved screens, groups and recents.
@MainActor @Observable
public final class Library {
    public private(set) var screens: [SavedScreen] = []
    public private(set) var groups: [ScreenGroup] = []
    public private(set) var recents: [RecentConnection] = []
    public var searchText = ""

    public static let maxRecents = 25
    private let fileURL: URL?

    /// - Parameter fileURL: where to persist; nil keeps the library in memory (previews, tests).
    public init(fileURL: URL?) {
        self.fileURL = fileURL
        load()
    }

    /// The default location for a storage mode.
    public static func defaultURL(storage: LibraryStorage, containerIdentifier: String? = nil) -> URL {
        let fm = FileManager.default
        if storage == .iCloud, let container = fm.url(forUbiquityContainerIdentifier: containerIdentifier) {
            let dir = container.appendingPathComponent("Documents", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("Library.farsight.json")
        }
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        let dir = support.appendingPathComponent("FarsightVNC", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Library.json")
    }

    // MARK: Queries

    public var filteredScreens: [SavedScreen] {
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let sorted = screens.sorted { ($0.isFavorite ? 0 : 1, $0.name.lowercased()) < ($1.isFavorite ? 0 : 1, $1.name.lowercased()) }
        guard !q.isEmpty else { return sorted }
        return sorted.filter {
            $0.name.lowercased().contains(q) || $0.host.lowercased().contains(q)
                || $0.tags.contains { $0.lowercased().contains(q) }
        }
    }

    public func screens(in group: ScreenGroup?) -> [SavedScreen] {
        filteredScreens.filter { $0.groupID == group?.id }
    }

    public var favorites: [SavedScreen] { filteredScreens.filter(\.isFavorite) }

    public func screen(id: UUID) -> SavedScreen? { screens.first { $0.id == id } }

    /// Resolves a `farsight://name` URL: exact name, then host, case-insensitively.
    public func screen(matching nameOrHost: String) -> SavedScreen? {
        let k = nameOrHost.lowercased()
        return screens.first { $0.name.lowercased() == k } ?? screens.first { $0.host.lowercased() == k }
    }

    // MARK: Mutations

    public func upsert(_ screen: SavedScreen) {
        if let i = screens.firstIndex(where: { $0.id == screen.id }) { screens[i] = screen } else { screens.append(screen) }
        save()
    }

    public func delete(_ id: UUID) {
        screens.removeAll { $0.id == id }
        save()
    }

    public func duplicate(_ id: UUID) -> SavedScreen? {
        guard var copy = screen(id: id) else { return nil }
        copy.id = UUID()
        copy.name += " Copy"
        copy.createdAt = Date()
        copy.lastConnectedAt = nil
        screens.append(copy)
        save()
        return copy
    }

    public func toggleFavorite(_ id: UUID) {
        guard let i = screens.firstIndex(where: { $0.id == id }) else { return }
        screens[i].isFavorite.toggle()
        save()
    }

    public func markConnected(_ id: UUID, display: Int? = nil) {
        guard let i = screens.firstIndex(where: { $0.id == id }) else { return }
        screens[i].lastConnectedAt = Date()
        if let display, screens[i].rememberDisplay { screens[i].lastDisplay = display }
        save()
    }

    public func addGroup(_ group: ScreenGroup) { groups.append(group); save() }

    public func renameGroup(_ id: UUID, to name: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].name = name
        save()
    }

    /// Deletes a group; its screens become ungrouped rather than deleted.
    public func deleteGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
        for i in screens.indices where screens[i].groupID == id { screens[i].groupID = nil }
        save()
    }

    public func move(_ screenID: UUID, to group: UUID?) {
        guard let i = screens.firstIndex(where: { $0.id == screenID }) else { return }
        screens[i].groupID = group
        save()
    }

    public func addRecent(host: String, port: UInt16, username: String?, viaSSH: Bool = false) {
        recents.removeAll { $0.host == host && $0.port == port }
        recents.insert(RecentConnection(host: host, port: port, username: username, connectedAt: Date(), viaSSH: viaSSH), at: 0)
        if recents.count > Self.maxRecents { recents.removeLast(recents.count - Self.maxRecents) }
        save()
    }

    public func clearRecents() { recents.removeAll(); save() }

    /// Promotes a recent connection to a saved screen.
    @discardableResult
    public func save(recent: RecentConnection, name: String? = nil) -> SavedScreen {
        var s = SavedScreen(name: name ?? recent.host, host: recent.host, port: recent.port)
        s.username = recent.username ?? ""
        s.authMethod = recent.username == nil ? .vncPassword : .macUser
        upsert(s)
        return s
    }

    // MARK: Import / export

    public var snapshot: LibrarySnapshot {
        var s = LibrarySnapshot()
        s.screens = screens; s.groups = groups; s.recents = recents
        return s
    }

    public func replace(with snapshot: LibrarySnapshot) {
        screens = snapshot.screens; groups = snapshot.groups; recents = snapshot.recents
        save()
    }

    public func exportJSON() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(snapshot)
    }

    /// Merges screens and groups from an export, skipping IDs that already exist.
    public func importJSON(_ data: Data) throws -> Int {
        let dec = JSONDecoder()
        let incoming = try dec.decode(LibrarySnapshot.self, from: data)
        let known = Set(screens.map(\.id)), knownGroups = Set(groups.map(\.id))
        groups += incoming.groups.filter { !knownGroups.contains($0.id) }
        let new = incoming.screens.filter { !known.contains($0.id) }
        screens += new
        save()
        return new.count
    }

    // MARK: Persistence

    private func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder()
        guard let snap = try? dec.decode(LibrarySnapshot.self, from: data) else { return }
        screens = snap.screens; groups = snap.groups; recents = snap.recents
    }

    private func save() {
        guard let fileURL, let data = try? exportJSON() else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }
}
