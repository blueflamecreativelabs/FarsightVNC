import Foundation
import Testing
import FarsightRFB
@testable import FarsightCore

/// Regression tests for the second adversarial review.
@MainActor @Suite struct LibrarySyncTests {
    func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("farsight-r2-\(UUID().uuidString)/Library.json")
    }

    @Test func corruptSSHFailsClosedAndIsKeptOnDisk() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        {"version": 2, "screens": [
          {"name": "Good", "host": "g.local"},
          {"name": "Bad", "host": "b.local", "ssh": {"enabled": "yes"}},
          {"name": "Port", "host": "p.local", "ssh": {"enabled": true, "port": "twenty-two"}},
          {"name": "Junk", "host": "j.local", "ssh": 7}
        ]}
        """#.utf8).write(to: url)
        let lib = Library(fileURL: url)
        #expect(lib.screens.count == 4)
        for name in ["Bad", "Port", "Junk"] {
            #expect(lib.screens.first { $0.name == name }?.ssh.enabled == true, "\(name) must keep its tunnel on")
        }
        lib.toggleFavorite(try #require(lib.screens.first { $0.name == "Good" }).id) // forces a save
        let reloaded = Library(fileURL: url)
        #expect(Set(reloaded.screens.map(\.name)) == ["Good", "Bad", "Port", "Junk"])
        #expect(reloaded.screens.first { $0.name == "Bad" }?.ssh.enabled == true)
    }

    @Test func unreadableEntriesAreBackedUpBeforeSaving() throws {
        let url = tempURL()
        let dir = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"version": 2, "screens": [{"name": "Fine", "host": "f"}, {"name": 42}]}"#.utf8).write(to: url)
        let lib = Library(fileURL: url)
        #expect(lib.recoveryNotice != nil)
        let backups = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("Library.partial-") }
        #expect(backups.count == 1)
    }

    @Test func entriesWithoutIDsGetStableIDs() throws {
        let json = Data(#"{"version": 2, "screens": [{"name": "A", "host": "a.local"}]}"#.utf8)
        let one = try JSONDecoder().decode(LibrarySnapshot.self, from: json)
        let two = try JSONDecoder().decode(LibrarySnapshot.self, from: json)
        #expect(one.screens.first?.id == two.screens.first?.id)
        #expect(LibrarySnapshot.merge(one, two).screens.count == 1)
    }

    @Test func clearRecentsSurvivesMergeWithAnOlderCopy() {
        let lib = Library(fileURL: nil)
        lib.addRecent(host: "a", port: 5900, username: nil)
        let before = lib.snapshot
        lib.clearRecents()
        let merged = LibrarySnapshot.merge(lib.snapshot, before)
        #expect(merged.recents.isEmpty)
    }

    @Test func undoingClearRecentsSurvivesMerge() {
        let lib = Library(fileURL: nil)
        lib.addRecent(host: "a", port: 5900, username: nil)
        let cleared = lib.clearRecents()
        let afterClear = lib.snapshot
        lib.restoreRecents(cleared)
        let merged = LibrarySnapshot.merge(lib.snapshot, afterClear)
        #expect(merged.recents.map(\.host) == ["a"])
    }

    @Test func restoredGroupBeatsItsTombstone() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let lib = Library(fileURL: url)
        let g = ScreenGroup(name: "Lab")
        lib.addGroup(g)
        let r = try #require(lib.deleteGroup(g.id))
        lib.restoreGroup(r.group, members: r.members)
        #expect(lib.groups.map(\.name) == ["Lab"])
        let reloaded = Library(fileURL: url)
        #expect(reloaded.groups.map(\.name) == ["Lab"])
    }

    @Test func newestGroupRenameWins() {
        var g = ScreenGroup(name: "Old")
        g.modifiedAt = Date(timeIntervalSince1970: 100)
        var renamed = g
        renamed.name = "New"
        renamed.modifiedAt = Date(timeIntervalSince1970: 200)
        var a = LibrarySnapshot(), b = LibrarySnapshot()
        a.groups = [g]; b.groups = [renamed]
        #expect(LibrarySnapshot.merge(a, b).groups.map(\.name) == ["New"])
        #expect(LibrarySnapshot.merge(b, a).groups.map(\.name) == ["New"])
    }

    @Test func importRevivesDeletedComputersWithoutPrivileges() throws {
        let lib = Library(fileURL: nil)
        var s = SavedScreen(name: "A", host: "a.local")
        s.ssh.keyName = "Work"
        s.sharedClipboard = true
        lib.upsert(s)
        let export = try lib.exportJSON()
        lib.delete(s.id)
        #expect(try lib.importJSON(export) == 1)
        let merged = LibrarySnapshot.merge(lib.snapshot, lib.snapshot)
        let imported = try #require(merged.screens.first)
        #expect(imported.id != s.id && imported.name == "A") // fresh id: never inherits Keychain secrets
        #expect(try lib.importJSON(export) == 0) // same name and address: not imported twice
        #expect(imported.ssh.keyName == nil)
        #expect(!imported.sharedClipboard)
    }
}

@Suite struct SessionHardeningTests {
    @Test func serverSignInTextIsSanitizedAndAttributed() {
        let m = RemoteSession.signInFailureMessage(serverReason: "Call \u{202E}1-800\u{1B}[2J now", name: "Studio")
        #expect(m.hasPrefix("The password or account name wasn't accepted."))
        #expect(m.contains("Message from Studio:"))
        #expect(!m.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x1B })
        let long = RemoteSession.signInFailureMessage(serverReason: String(repeating: "x", count: 500), name: "S")
        #expect(long.count < 250)
        #expect(RemoteSession.signInFailureMessage(serverReason: "  \n", name: "S") == "The password or account name wasn't accepted.")
    }

    @Test func pointerMovesCoalesceButStayOrdered() {
        let c = PointerCoalescer()
        let first = c.offer(x: 1, y: 1, buttons: 0)
        #expect(first != nil)
        #expect(c.offer(x: 2, y: 2, buttons: 0) == nil) // folded into the queued run
        #expect(c.offer(x: 3, y: 3, buttons: 0) == nil)
        c.seal() // e.g. a button press is queued now
        let second = c.offer(x: 4, y: 4, buttons: 1)
        #expect(second != nil && second != first)
        #expect(c.take(first!) == .init(x: 3, y: 3, buttons: 0))
        #expect(c.take(second!) == .init(x: 4, y: 4, buttons: 1))
        #expect(c.take(first!) == nil)
        // After its run is consumed, the next move queues a fresh marker.
        #expect(c.offer(x: 5, y: 5, buttons: 1) != nil)
    }

    @Test func unsavedSSHOffersNoAmbientIdentities() {
        var o = SSHTunnel.Options(sshHost: "gw.example", username: "me")
        o.restrictIdentities = true
        let args = SSHTunnel(options: o).arguments(socketPath: "/tmp/s", keyPath: nil)
        #expect(args.contains("IdentityAgent=none"))
        #expect(args.contains("IdentitiesOnly=yes"))
        let saved = SSHTunnel(options: SSHTunnel.Options(sshHost: "gw.example", username: "me"))
            .arguments(socketPath: "/tmp/s", keyPath: nil)
        #expect(!saved.contains("IdentityAgent=none"))
    }
}

#if os(macOS)
@Suite struct SSHHousekeepingTests {
    @Test func trustAddsANewlineWhenTheFileLacksOne() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("farsight-kh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("known_hosts")
        try Data("old.example ssh-ed25519 AAAA".utf8).write(to: file)
        var p = HostKeyPrompt(host: "new.example", port: 22, fingerprints: [], knownHostsLines: ["new.example ssh-ed25519 BBBB"])
        p.knownHostsFiles = [file.path]
        try HostKeys.trust(p)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines == ["old.example ssh-ed25519 AAAA", "new.example ssh-ed25519 BBBB"])
    }

    @Test func reapStaleSparesLiveOwnersAndReapsDeadOnes() throws {
        let fm = FileManager.default
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let live = tmp.appendingPathComponent(SSHTunnel.directoryPrefix + "test-live-\(UUID().uuidString.prefix(6))")
        let dead = tmp.appendingPathComponent(SSHTunnel.directoryPrefix + "test-dead-\(UUID().uuidString.prefix(6))")
        let legacy = tmp.appendingPathComponent(SSHTunnel.directoryPrefix + "test-legacy-\(UUID().uuidString.prefix(6))")
        defer { for d in [live, dead, legacy] { try? fm.removeItem(at: d) } }
        for d in [live, dead, legacy] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        StagingOwner.mark(live)
        // A pid that is ours but with a start time that can't match: a "reused" pid.
        try Data("\(getpid()) 1".utf8).write(to: dead.appendingPathComponent("owner"))
        SSHTunnel.reapStale()
        #expect(fm.fileExists(atPath: live.path))
        #expect(!fm.fileExists(atPath: dead.path))
        #expect(fm.fileExists(atPath: legacy.path)) // no owner record: not ours to judge
    }

    @Test func stopDuringStartIsSafe() async throws {
        // Stopping before start() runs makes start fail fast instead of launching ssh.
        let t = SSHTunnel(options: SSHTunnel.Options(sshHost: "localhost", username: ""))
        t.stop()
        #expect(t.socketPath == nil)
        #expect(!t.isRunning)
    }
}
#endif
