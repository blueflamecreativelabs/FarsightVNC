import Foundation
import Testing
@testable import FarsightCore

/// The library must never overwrite data it can't fully read, whenever that data appears.
@MainActor @Suite struct LibrarySafetyTests {
    private func tempLibraryURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("farsight-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("Library.json")
    }

    @Test func newerFileWrittenAfterLaunchIsNeverDowngraded() throws {
        let url = try tempLibraryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let lib = Library(fileURL: url)
        lib.upsert(SavedScreen(name: "A", host: "a"))
        // Another device upgrades the file to a future format.
        let future = Data(#"{"version": 99, "screens": [], "futureField": true}"#.utf8)
        try future.write(to: url)
        lib.upsert(SavedScreen(name: "B", host: "b"))
        #expect(lib.issue == .newerVersion(99))
        #expect(try Data(contentsOf: url) == future)
    }

    @Test func fileThatBecomesUnreadableIsBackedUpNotOverwritten() throws {
        let url = try tempLibraryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let lib = Library(fileURL: url)
        lib.upsert(SavedScreen(name: "A", host: "a"))
        let garbage = Data("{ half-synced".utf8)
        try garbage.write(to: url)
        lib.upsert(SavedScreen(name: "B", host: "b"))
        guard case .unreadable(let backup?) = lib.issue else { Issue.record("expected unreadable with backup"); return }
        #expect(try Data(contentsOf: url) == garbage)
        #expect(try Data(contentsOf: backup) == garbage)
    }

    @Test func libraryBecomesEditableWhenAGoodFileArrives() throws {
        let url = try tempLibraryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Data("garbage".utf8).write(to: url)
        let lib = Library(fileURL: url)
        #expect(lib.isReadOnly)
        try Library(fileURL: nil).exportJSON().write(to: url)
        lib.reloadFromDisk()
        #expect(!lib.isReadOnly)
    }

    @Test func identicalBackupsAreReusedAndOldOnesPruned() throws {
        let url = try tempLibraryURL()
        let dir = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("one".utf8).write(to: url)
        let a = Library.backUp(url, kind: "test")
        let b = Library.backUp(url, kind: "test")
        #expect(a != nil && a?.lastPathComponent == b?.lastPathComponent)
        for i in 0..<8 { try Data("v\(i)".utf8).write(to: url); _ = Library.backUp(url, kind: "test", keep: 3) }
        let count = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("Library.test-") }.count
        #expect(count <= 3)
    }

    @Test func farFutureTimestampsAreClamped() throws {
        var s = SavedScreen(name: "Evil", host: "evil.example")
        s.modifiedAt = Date().addingTimeInterval(86_400 * 365 * 70)
        var snap = LibrarySnapshot()
        snap.screens = [s]
        snap.tombstones = [UUID(): Date().addingTimeInterval(86_400 * 365)]
        let decoded = try JSONDecoder().decode(LibrarySnapshot.self, from: JSONEncoder().encode(snap))
        let limit = Date().addingTimeInterval(301)
        #expect(decoded.screens[0].modifiedAt <= limit)
        #expect(decoded.tombstones.values.allSatisfy { $0 <= limit })
    }

    @Test func mergeKeepsTheLatestLastConnectedOnATie() {
        var a = SavedScreen(name: "A", host: "a")
        var b = a
        a.lastConnectedAt = Date(timeIntervalSince1970: 1000)
        b.lastConnectedAt = Date(timeIntervalSince1970: 2000)
        var x = LibrarySnapshot(); x.screens = [a]
        var y = LibrarySnapshot(); y.screens = [b]
        #expect(LibrarySnapshot.merge(x, y).screens[0].lastConnectedAt == Date(timeIntervalSince1970: 2000))
    }

    @Test func replaceOverwritesInsteadOfMerging() throws {
        let url = try tempLibraryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let lib = Library(fileURL: url)
        lib.upsert(SavedScreen(name: "Old", host: "old"))
        lib.replace(with: LibrarySnapshot())
        #expect(Library(fileURL: url).screens.isEmpty)
    }

    @Test func savingARecentDoesNothingUntilConfirmed() {
        let lib = Library(fileURL: nil)
        lib.addRecent(host: "h", port: 5900, username: nil)
        _ = lib.screen(from: lib.recents[0])
        #expect(lib.screens.isEmpty)
    }
}

@Suite struct CredentialBindingTests {
    @Test func passwordIsWithheldWhenTheDestinationChanges() throws {
        let store = MemoryCredentialStore()
        var s = SavedScreen(name: "Studio", host: "studio.local")
        try store.setPassword("secret", for: s.id, binding: s.passwordBinding)
        #expect(store.password(for: s.id, binding: s.passwordBinding) == "secret")
        s.host = "attacker.example"
        #expect(store.password(for: s.id, binding: s.passwordBinding) == nil)
        s.host = "studio.local"; s.ssh.enabled = false; s.authMethod = s.authMethod == .macUser ? .vncPassword : .macUser
        #expect(store.password(for: s.id, binding: s.passwordBinding) == nil)
    }

    @Test func bindingIgnoresCosmeticChanges() {
        var s = SavedScreen(name: "Studio", host: "Studio.Local")
        let before = s.passwordBinding
        s.name = "Renamed"; s.isFavorite.toggle(); s.host = "studio.local"
        #expect(s.passwordBinding == before)
    }
}

@Suite struct SSHHardeningTests {
    @Test func sshErrorTextIsSanitizedAndOnlyRealAlarmsMatch() {
        let banner = "Welcome\nWARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! run evil\u{1B}[2J\nPermission denied (publickey)."
        #expect(SSHTunnel.summarize(banner) == "Permission denied (publickey).")
        let real = "@@@@@@@@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n@@@@@@@@@@@@\nmore"
        #expect(SSHTunnel.summarize(real).hasPrefix("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED"))
    }

    @Test func linkTargetsUseFarsightsOwnKnownHosts() {
        var o = SSHTunnel.Options(sshHost: "gw.example", username: "me")
        o.restrictIdentities = true
        let args = SSHTunnel(options: o).arguments(socketPath: "/tmp/s", keyPath: nil)
        #expect(args.contains { $0.hasPrefix("UserKnownHostsFile=") && $0.contains("farsight_known_hosts") })
        let saved = SSHTunnel(options: SSHTunnel.Options(sshHost: "gw.example", username: "me")).arguments(socketPath: "/tmp/s", keyPath: nil)
        #expect(!saved.contains { $0.contains("farsight_known_hosts") })
    }

    @Test func carrierGradeNATIsNotTrustedWithoutTailscale() {
        #expect(NetworkLocality.isCGNAT("100.101.102.103"))
        #expect(!NetworkLocality.isCGNAT("100.128.0.1"))
        if !NetworkLocality.hasOverlayInterface() {
            #expect(NetworkLocality.needsEncryptionWarning("100.101.102.103"))
        }
    }
}
