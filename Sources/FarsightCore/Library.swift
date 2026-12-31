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
    /// Format version. Files from a newer version are opened read-only, never overwritten.
    public static let currentVersion = 2

    public var version = LibrarySnapshot.currentVersion
    public var screens: [SavedScreen] = []
    public var groups: [ScreenGroup] = []
    public var recents: [RecentConnection] = []
    /// IDs of deleted computers and groups, with deletion time, so a merge with another
    /// device's older copy doesn't bring them back. Pruned after 90 days.
    public var tombstones: [UUID: Date] = [:]
    /// "Clear Recents" as a last-writer-wins register: recents connected before
    /// `recentsClearedAt` are hidden everywhere; `recentsClearedChangedAt` orders clear vs. undo.
    public var recentsClearedAt: Date?
    public var recentsClearedChangedAt: Date?
    /// Entries in the file that couldn't be decoded (not persisted). Non-zero means the file
    /// holds data this build would lose by saving, so the library backs it up first.
    public var droppedEntries = 0
    public init() {}

    enum CodingKeys: String, CodingKey {
        case version, screens, groups, recents, tombstones, recentsClearedAt, recentsClearedChangedAt
    }

    public static func == (a: LibrarySnapshot, b: LibrarySnapshot) -> Bool {
        a.version == b.version && a.screens == b.screens && a.groups == b.groups && a.recents == b.recents
            && a.tombstones == b.tombstones && a.recentsClearedAt == b.recentsClearedAt
            && a.recentsClearedChangedAt == b.recentsClearedChangedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = ((try? c.decodeIfPresent(Int.self, forKey: .version)) ?? nil) ?? 1
        // Lossy arrays: one damaged entry must not cost the user every other computer.
        let rawScreens = (try? c.decodeIfPresent([Lossy<SavedScreen>].self, forKey: .screens)) ?? []
        let rawGroups = (try? c.decodeIfPresent([Lossy<ScreenGroup>].self, forKey: .groups)) ?? []
        let rawRecents = (try? c.decodeIfPresent([Lossy<RecentConnection>].self, forKey: .recents)) ?? []
        screens = rawScreens.compactMap(\.value)
        groups = rawGroups.compactMap(\.value)
        recents = rawRecents.compactMap(\.value)
        droppedEntries = (rawScreens.count - screens.count) + (rawGroups.count - groups.count)
        tombstones = ((try? c.decodeIfPresent([UUID: Date].self, forKey: .tombstones)) ?? nil) ?? [:]
        recentsClearedAt = (try? c.decodeIfPresent(Date.self, forKey: .recentsClearedAt)) ?? nil
        recentsClearedChangedAt = (try? c.decodeIfPresent(Date.self, forKey: .recentsClearedChangedAt)) ?? nil
        clampFutureDates()
    }

    /// Edit and deletion times decide merges, so a far-future stamp (a skewed clock, or a
    /// tampered file) would make that copy win forever and undo every later fix or delete.
    /// Anything more than a few minutes ahead is treated as "now".
    mutating func clampFutureDates(now: Date = Date()) {
        let limit = now.addingTimeInterval(300)
        for i in screens.indices where screens[i].modifiedAt > limit { screens[i].modifiedAt = limit }
        for i in groups.indices where groups[i].modifiedAt > limit { groups[i].modifiedAt = limit }
        for (id, d) in tombstones where d > limit { tombstones[id] = limit }
        if let d = recentsClearedChangedAt, d > limit { recentsClearedChangedAt = limit }
        if let d = recentsClearedAt, d > limit { recentsClearedAt = limit }
    }

    /// Combines two copies of the library, keeping the newer edit of each computer and honouring
    /// deletions from either side.
    public static func merge(_ a: LibrarySnapshot, _ b: LibrarySnapshot, now: Date = Date()) -> LibrarySnapshot {
        var out = LibrarySnapshot()
        out.tombstones = a.tombstones.merging(b.tombstones, uniquingKeysWith: max)
            .filter { now.timeIntervalSince($0.value) < 90 * 86_400 }
        var byID: [UUID: SavedScreen] = [:]
        for s in a.screens + b.screens {
            guard let existing = byID[s.id] else { byID[s.id] = s; continue }
            // Newest edit wins; "last connected" is usage, not an edit, so keep the latest of either.
            var winner = existing.modifiedAt >= s.modifiedAt ? existing : s
            winner.lastConnectedAt = [existing.lastConnectedAt, s.lastConnectedAt].compactMap { $0 }.max()
            byID[s.id] = winner
        }
        let order = (a.screens + b.screens).map(\.id)
        var seen = Set<UUID>()
        out.screens = order.compactMap { id in
            guard seen.insert(id).inserted, let s = byID[id] else { return nil }
            if let deleted = out.tombstones[id], deleted >= s.modifiedAt { return nil }
            return s
        }
        var groupsByID: [UUID: ScreenGroup] = [:]
        for g in a.groups + b.groups {
            if let existing = groupsByID[g.id], existing.modifiedAt >= g.modifiedAt { continue }
            groupsByID[g.id] = g
        }
        var groupSeen = Set<UUID>()
        out.groups = (a.groups + b.groups).map(\.id).compactMap { id in
            guard groupSeen.insert(id).inserted, let g = groupsByID[id] else { return nil }
            if let deleted = out.tombstones[id], deleted >= g.modifiedAt { return nil }
            return g
        }
        // The newer clear/undo wins.
        let aChanged = a.recentsClearedChangedAt ?? .distantPast, bChanged = b.recentsClearedChangedAt ?? .distantPast
        let winner = aChanged >= bChanged ? a : b
        out.recentsClearedAt = winner.recentsClearedAt
        out.recentsClearedChangedAt = winner.recentsClearedChangedAt
        let cutoff = out.recentsClearedAt ?? .distantPast
        var recentKeys = Set<String>()
        out.recents = (a.recents + b.recents).sorted { $0.connectedAt > $1.connectedAt }
            .filter { $0.connectedAt > cutoff && recentKeys.insert("\($0.host):\($0.port)").inserted }
            .prefix(Library.maxRecents).map { $0 }
        return out
    }
}

/// Decodes an element if possible, otherwise yields nil instead of failing the array.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// The user's saved computers, groups and recents.
@MainActor @Observable
public final class Library {
    /// Why the library is not (fully) usable right now.
    public enum Issue: Equatable, Sendable {
        /// The file couldn't be read; it was preserved at `backup` and the library is read-only.
        case unreadable(backup: URL?)
        /// Written by a newer version of Farsight: shown read-only so it is never downgraded.
        case newerVersion(Int)
        /// Waiting for iCloud Drive to download the library to this device.
        case downloading
    }

    public private(set) var screens: [SavedScreen] = []
    public private(set) var groups: [ScreenGroup] = []
    public private(set) var recents: [RecentConnection] = []
    public private(set) var issue: Issue?
    /// The last save failed (disk full, permissions…); edits are kept in memory.
    public private(set) var saveError: String?
    /// Some entries couldn't be read and the original file was copied aside before saving.
    public private(set) var recoveryNotice: String?
    public var searchText = ""

    public nonisolated static let maxRecents = 25
    private let fileURL: URL?
    private var tombstones: [UUID: Date] = [:]
    private var recentsClearedAt: Date?
    private var recentsClearedChangedAt: Date?
    @ObservationIgnored private var watcher: LibraryFileWatcher?
    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    /// Saves are blocked while the on-disk copy is unreadable, newer, or not downloaded:
    /// writing then would replace the user's real library with an empty one.
    public var isReadOnly: Bool { issue != nil }

    /// - Parameter fileURL: where to persist; nil keeps the library in memory (previews, tests).
    public init(fileURL: URL?, watchForChanges: Bool = false) {
        self.fileURL = fileURL
        load()
        if watchForChanges, let fileURL {
            watcher = LibraryFileWatcher(url: fileURL) { [weak self] in
                Task { @MainActor in self?.reloadFromDisk() }
            }
        }
    }

    deinit {
        watcher?.invalidate()
        downloadTask?.cancel()
    }

    /// The location for a storage mode, and the mode actually in effect: iCloud falls back to
    /// local storage when the container is unavailable (signed out, or a build without the
    /// iCloud entitlement), and callers should tell the user.
    public nonisolated static func location(storage: LibraryStorage, containerIdentifier: String? = nil) -> (url: URL, storage: LibraryStorage) {
        let fm = FileManager.default
        if storage == .iCloud, let container = fm.url(forUbiquityContainerIdentifier: containerIdentifier) {
            let dir = container.appendingPathComponent("Documents", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return (dir.appendingPathComponent("Library.farsight.json"), .iCloud)
        }
        let support = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        let dir = support.appendingPathComponent("FarsightVNC", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir.appendingPathComponent("Library.json"), .local)
    }

    public nonisolated static func defaultURL(storage: LibraryStorage, containerIdentifier: String? = nil) -> URL {
        location(storage: storage, containerIdentifier: containerIdentifier).url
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

    /// A saved computer with this host and port, if any (used to vet links).
    public func screen(host: String, port: UInt16) -> SavedScreen? {
        let h = host.lowercased()
        return screens.first { $0.host.lowercased() == h && $0.port == port }
    }

    // MARK: Mutations

    private func edit(_ id: UUID, _ change: (inout SavedScreen) -> Void) {
        guard let i = screens.firstIndex(where: { $0.id == id }) else { return }
        change(&screens[i])
        screens[i].modifiedAt = Date()
        save()
    }

    public func upsert(_ screen: SavedScreen) {
        var s = screen
        s.modifiedAt = Date()
        if let i = screens.firstIndex(where: { $0.id == s.id }) { screens[i] = s } else { screens.append(s) }
        tombstones[s.id] = nil
        save()
    }

    /// Removes a computer and returns it, so the caller can offer Undo (`restore`).
    @discardableResult
    public func delete(_ id: UUID) -> SavedScreen? {
        guard let i = screens.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = screens.remove(at: i)
        tombstones[id] = Date()
        save()
        return removed
    }

    /// Undoes `delete`.
    public func restore(_ screen: SavedScreen) { upsert(screen) }

    public func duplicate(_ id: UUID) -> SavedScreen? {
        guard var copy = screen(id: id) else { return nil }
        copy.id = UUID()
        copy.name += " Copy"
        copy.createdAt = Date()
        copy.lastConnectedAt = nil
        upsert(copy)
        return copy
    }

    public func toggleFavorite(_ id: UUID) { edit(id) { $0.isFavorite.toggle() } }

    /// Usage bookkeeping. It doesn't bump `modifiedAt`: merges keep whole records by newest
    /// edit, and a connect on one device must not override a settings change made on another.
    public func markConnected(_ id: UUID, display: Int? = nil) {
        guard let i = screens.firstIndex(where: { $0.id == id }) else { return }
        screens[i].lastConnectedAt = Date()
        if let display, screens[i].rememberDisplay { screens[i].lastDisplay = display }
        save()
    }

    public func addGroup(_ group: ScreenGroup) {
        var g = group
        g.modifiedAt = Date()
        groups.removeAll { $0.id == g.id }
        groups.append(g)
        tombstones[g.id] = nil
        save()
    }

    public func renameGroup(_ id: UUID, to name: String) {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[i].name = name
        groups[i].modifiedAt = Date()
        save()
    }

    /// Deletes a group; its computers become ungrouped rather than deleted. Returns what is
    /// needed to undo.
    @discardableResult
    public func deleteGroup(_ id: UUID) -> (group: ScreenGroup, members: [UUID])? {
        guard let i = groups.firstIndex(where: { $0.id == id }) else { return nil }
        let group = groups.remove(at: i)
        var members: [UUID] = []
        for j in screens.indices where screens[j].groupID == id {
            screens[j].groupID = nil
            screens[j].modifiedAt = Date()
            members.append(screens[j].id)
        }
        tombstones[id] = Date()
        save()
        return (group, members)
    }

    public func restoreGroup(_ group: ScreenGroup, members: [UUID]) {
        addGroup(group)
        for id in members { move(id, to: group.id) }
    }

    public func move(_ screenID: UUID, to group: UUID?) { edit(screenID) { $0.groupID = group } }

    public func addRecent(host: String, port: UInt16, username: String?, viaSSH: Bool = false, vncPort: UInt16? = nil) {
        recents.removeAll { $0.host == host && $0.port == port }
        recents.insert(RecentConnection(host: host, port: port, username: username, connectedAt: Date(),
                                        viaSSH: viaSSH, vncPort: vncPort), at: 0)
        if recents.count > Self.maxRecents { recents.removeLast(recents.count - Self.maxRecents) }
        save()
    }

    /// What `clearRecents` removed, for Undo.
    public struct ClearedRecents: Equatable, Sendable {
        public var recents: [RecentConnection]
        var previousClearedAt: Date?
    }

    @discardableResult
    public func clearRecents() -> ClearedRecents {
        let old = ClearedRecents(recents: recents, previousClearedAt: recentsClearedAt)
        let now = Date()
        // Cover entries stamped slightly in the future by another device's clock, but never so
        // far ahead that new connections stay hidden.
        recentsClearedAt = min(max(now, recents.map(\.connectedAt).max() ?? now), now.addingTimeInterval(300))
        recents.removeAll()
        recentsClearedChangedAt = now
        save()
        return old
    }

    public func restoreRecents(_ cleared: ClearedRecents) {
        // Keep anything connected during the undo window, then the restored list.
        var seen = Set(recents.map { "\($0.host):\($0.port)" })
        recents += cleared.recents.filter { seen.insert("\($0.host):\($0.port)").inserted }
        recents.sort { $0.connectedAt > $1.connectedAt }
        if recents.count > Self.maxRecents { recents.removeLast(recents.count - Self.maxRecents) }
        recentsClearedAt = cleared.previousClearedAt
        recentsClearedChangedAt = Date()
        save()
    }

    /// Promotes a recent connection to a saved computer.
    @discardableResult
    public func save(recent: RecentConnection, name: String? = nil) -> SavedScreen {
        let s = screen(from: recent, name: name)
        upsert(s)
        return s
    }

    /// A computer built from a recent connection, not yet saved.
    public func screen(from recent: RecentConnection, name: String? = nil) -> SavedScreen {
        var s = SavedScreen(name: name ?? recent.host, host: recent.host, port: recent.port)
        if recent.viaSSH {
            // Keep the tunnel: saving an SSH recent must not turn it into a clear-text computer.
            s.port = recent.vncPort ?? 5900
            s.ssh.enabled = true
            s.ssh.host = recent.host
            s.ssh.port = recent.port
            s.ssh.username = recent.username ?? ""
            s.authMethod = .vncPassword
        } else {
            s.username = recent.username ?? ""
            s.authMethod = recent.username == nil ? .vncPassword : .macUser
        }
        return s
    }

    // MARK: Import / export

    public var snapshot: LibrarySnapshot {
        var s = LibrarySnapshot()
        s.screens = screens; s.groups = groups; s.recents = recents; s.tombstones = tombstones
        s.recentsClearedAt = recentsClearedAt; s.recentsClearedChangedAt = recentsClearedChangedAt
        return s
    }

    private func apply(_ snap: LibrarySnapshot) {
        screens = snap.screens; groups = snap.groups; recents = snap.recents; tombstones = snap.tombstones
        recentsClearedAt = snap.recentsClearedAt; recentsClearedChangedAt = snap.recentsClearedChangedAt
    }

    /// Replaces the whole library, overwriting the file instead of merging with it.
    public func replace(with snapshot: LibrarySnapshot) {
        apply(snapshot)
        save(overwrite: true)
    }

    public func exportJSON() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(snapshot)
    }

    /// Merges computers and groups from an export, skipping IDs that already exist.
    /// Entries with unusable hosts or SSH settings are dropped rather than imported.
    ///
    /// An export is a file from anywhere, so imported computers don't inherit privileges that
    /// only the user should grant: which stored SSH key to use, and clipboard sharing.
    public func importJSON(_ data: Data) throws -> Int {
        guard !isReadOnly else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey: "The library is read-only right now, so nothing was imported."])
        }
        let incoming = try JSONDecoder().decode(LibrarySnapshot.self, from: data)
        let known = Set(screens.map(\.id)), knownGroups = Set(groups.map(\.id))
        let now = Date()
        // Importing is an explicit choice: it revives anything deleted since the export.
        for var g in incoming.groups where !knownGroups.contains(g.id) {
            g.modifiedAt = now
            tombstones[g.id] = nil
            groups.append(g)
        }
        // Skip computers already here (same id, or same name and address).
        let knownAddresses = Set(screens.map { "\($0.name)\u{0}\($0.address)" })
        let new = incoming.screens.filter { s in
            !known.contains(s.id) && !knownAddresses.contains("\(s.name)\u{0}\(s.address)")
                && (s.host.isEmpty ? s.bonjourName != nil : SSHValidation.isValidHost(s.host))
                && (!s.ssh.enabled || (SSHValidation.isValidUsername(s.ssh.username)
                                       && (s.ssh.host.isEmpty || SSHValidation.isValidHost(s.ssh.host))))
        }
        for var s in new {
            // A fresh id: Keychain secrets are keyed by id, so an imported entry must never
            // inherit another computer's saved password.
            s.id = UUID()
            s.ssh.keyName = nil
            s.sharedClipboard = false
            s.ssh.uploadDirectory = SSHTunnelSettings().uploadDirectory
            s.modifiedAt = now
            tombstones[s.id] = nil
            screens.append(s)
        }
        save()
        return new.count
    }

    // MARK: Persistence

    enum ReadResult { case missing, placeholder, snapshot(LibrarySnapshot), unreadable }

    private nonisolated static func read(_ url: URL) -> ReadResult {
        let fm = FileManager.default
        var result = ReadResult.missing
        var coordError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordError) { u in
            guard fm.fileExists(atPath: u.path) else {
                // iCloud keeps not-yet-downloaded files as ".<name>.icloud" placeholders.
                let placeholder = u.deletingLastPathComponent().appendingPathComponent(".\(u.lastPathComponent).icloud")
                result = fm.fileExists(atPath: placeholder.path) ? .placeholder : .missing
                return
            }
            guard let data = try? Data(contentsOf: u),
                  let snap = try? JSONDecoder().decode(LibrarySnapshot.self, from: data) else {
                result = .unreadable
                return
            }
            result = .snapshot(snap)
        }
        if coordError != nil, case .missing = result { return .unreadable }
        return result
    }

    private func load() {
        guard let fileURL else { return }
        switch Self.read(fileURL) {
        case .missing:
            issue = nil
        case .snapshot(let snap):
            apply(snap)
            issue = snap.version > LibrarySnapshot.currentVersion ? .newerVersion(snap.version) : nil
            if snap.droppedEntries > 0 { preserveOriginal(of: fileURL, dropped: snap.droppedEntries) }
        case .placeholder:
            issue = .downloading
            try? FileManager.default.startDownloadingUbiquitousItem(at: fileURL)
            downloadTask?.cancel()
            downloadTask = Task { [weak self] in
                for _ in 0..<120 {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, self.issue == .downloading else { return }
                    self.load()
                }
            }
        case .unreadable:
            // Preserve the file so nothing is lost, then stay read-only until the user decides.
            let backup = Self.backUp(fileURL, kind: "unreadable")
            issue = .unreadable(backup: backup)
        }
    }

    /// Copies the library file aside as `Library.<kind>-<time>-<id>.json` and returns the copy.
    /// A backup with identical contents is reused, and only the newest few of each kind are
    /// kept (they sync to every device through iCloud).
    nonisolated static func backUp(_ url: URL, kind: String, keep: Int = 5) -> URL? {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dir = url.deletingLastPathComponent()
        let prefix = "Library.\(kind)-"
        let existing = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
        if let same = existing.first(where: { (try? Data(contentsOf: $0)) == data }) { return same }
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = dir.appendingPathComponent("\(prefix)\(stamp)-\(UUID().uuidString.prefix(6)).json")
        guard (try? data.write(to: backup, options: [.withoutOverwriting])) != nil else { return nil }
        let date: (URL) -> Date = { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        for old in existing.sorted(by: { date($0) > date($1) }).dropFirst(max(0, keep - 1)) { try? fm.removeItem(at: old) }
        return backup
    }

    /// Copies a file with unreadable entries aside, so the next save can't silently lose them.
    private func preserveOriginal(of url: URL, dropped: Int) {
        let backup = Self.backUp(url, kind: "partial")
        let what = dropped == 1 ? "1 entry" : "\(dropped) entries"
        recoveryNotice = backup.map {
            "\(what) in your library couldn't be read (perhaps saved by a newer Farsight). The original file was kept as \($0.lastPathComponent)."
        } ?? "\(what) in your library couldn't be read, and a backup couldn't be made. Changes won't be saved until you restart Farsight."
        if backup == nil { issue = .unreadable(backup: nil) }
    }

    public func dismissRecoveryNotice() { recoveryNotice = nil }

    /// Picks up edits made by another device or process.
    public func reloadFromDisk() {
        guard let fileURL else { return }
        switch Self.read(fileURL) {
        case .snapshot(let disk) where disk.version > LibrarySnapshot.currentVersion:
            // A newer Farsight on another device upgraded the file: stop writing to it.
            issue = .newerVersion(disk.version)
        case .snapshot(let disk):
            if disk.droppedEntries > 0 { preserveOriginal(of: fileURL, dropped: disk.droppedEntries) }
            let merged = LibrarySnapshot.merge(snapshot, disk)
            if merged != snapshot { apply(merged) }
            // A good file arrived (download finished, a conflict resolved): editable again.
            switch issue {
            case .downloading, .unreadable, .newerVersion: issue = nil
            case nil: break
            }
        case .unreadable:
            if case .unreadable = issue { return }
            issue = .unreadable(backup: Self.backUp(fileURL, kind: "unreadable"))
        case .missing, .placeholder:
            break
        }
    }

    /// Starts over with an empty library after the user has seen the "unreadable" warning.
    /// The damaged file stays in its backup.
    public func resetAfterUnreadable() {
        guard case .unreadable = issue else { return }
        issue = nil
        apply(LibrarySnapshot())
        save(overwrite: true)
    }

    private enum SaveBlock { case newer(Int), unreadable(URL?), backupFailed }

    private func save(overwrite: Bool = false) {
        guard let fileURL, !isReadOnly else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let local = snapshot
        var coordError: NSError?
        var writeError: Error?
        var mergedResult: LibrarySnapshot?
        var blocked: SaveBlock?
        var partialBackup: URL?
        // Read-merge-write under coordination so two devices (or windows) never clobber each other.
        NSFileCoordinator(filePresenter: watcher).coordinate(writingItemAt: fileURL, options: .forMerging, error: &coordError) { u in
            var merged = local
            switch overwrite ? .missing : Self.readUncoordinated(u) {
            case .snapshot(let disk) where disk.version > LibrarySnapshot.currentVersion:
                blocked = .newer(disk.version); return       // never downgrade a newer file
            case .snapshot(let disk):
                if disk.droppedEntries > 0 {
                    // Entries this build can't read: keep a copy before the merged write drops them.
                    guard let b = Self.backUp(u, kind: "partial") else { blocked = .backupFailed; return }
                    partialBackup = b
                }
                merged = LibrarySnapshot.merge(local, disk)
            case .unreadable:
                // Mid-sync or damaged: don't write over it; keep a copy and go read-only.
                blocked = .unreadable(Self.backUp(u, kind: "unreadable")); return
            case .missing, .placeholder:
                break
            }
            do {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                try enc.encode(merged).write(to: u, options: [.atomic])
            } catch { writeError = error }
            mergedResult = merged
        }
        switch blocked {
        case .newer(let v): issue = .newerVersion(v)
        case .unreadable(let b): issue = .unreadable(backup: b)
        case .backupFailed: writeError = CocoaError(.fileWriteUnknown)
        case nil: break
        }
        // Apply synchronously so a later mutation in the same turn isn't overwritten by a
        // stale asynchronous apply.
        if let mergedResult, mergedResult != local { apply(mergedResult) }
        if let partialBackup {
            recoveryNotice = "Some entries from another device couldn't be read here. The original file was kept as \(partialBackup.lastPathComponent)."
        }
        saveError = (coordError ?? writeError).map { "Couldn't save your library: \($0.localizedDescription)" }
    }

    private nonisolated static func readUncoordinated(_ url: URL) -> ReadResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(LibrarySnapshot.self, from: data) else { return .unreadable }
        return .snapshot(snap)
    }
}

/// Notifies when the library file changes underneath us (iCloud sync, another window).
final class LibraryFileWatcher: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let onChange: @Sendable () -> Void

    init(url: URL, onChange: @escaping @Sendable () -> Void) {
        presentedItemURL = url
        self.onChange = onChange
        super.init()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
        NSFileCoordinator.addFilePresenter(self)
    }

    /// NSFileCoordinator retains registered presenters, so deinit alone never runs.
    func invalidate() { NSFileCoordinator.removeFilePresenter(self) }

    func presentedItemDidChange() { onChange() }
}
