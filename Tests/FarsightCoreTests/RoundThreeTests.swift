import Foundation
import Testing
import FarsightRFB
@testable import FarsightCore

/// Regression tests for the third adversarial review.
@MainActor @Suite struct RoundThreeLibraryTests {
    @Test func savingAnSSHRecentKeepsTheTunnel() {
        let lib = Library(fileURL: nil)
        lib.addRecent(host: "gw.example", port: 2222, username: "me", viaSSH: true, vncPort: 5901)
        let s = lib.save(recent: lib.recents[0])
        #expect(s.ssh.enabled && s.ssh.host == "gw.example" && s.ssh.port == 2222 && s.ssh.username == "me")
        #expect(s.port == 5901)
    }

    @Test func undoingClearKeepsConnectionsMadeDuringTheUndoWindow() {
        let lib = Library(fileURL: nil)
        lib.addRecent(host: "old", port: 5900, username: nil)
        let cleared = lib.clearRecents()
        lib.addRecent(host: "new", port: 5900, username: nil)
        lib.restoreRecents(cleared)
        #expect(Set(lib.recents.map(\.host)) == ["old", "new"])
    }

    @Test func farFutureRecentsDontHideNewConnections() {
        let lib = Library(fileURL: nil)
        var snap = lib.snapshot
        snap.recents = [RecentConnection(host: "skewed", port: 5900, username: nil,
                                         connectedAt: Date().addingTimeInterval(86_400 * 30))]
        lib.replace(with: snap)
        lib.clearRecents()
        lib.addRecent(host: "fresh", port: 5900, username: nil)
        lib.addRecent(host: "fresher", port: 5901, username: nil)
        // The clear marker is capped near "now", so a merge keeps recents made an hour later.
        var later = lib.snapshot
        later.recents = [RecentConnection(host: "later", port: 1, username: nil, connectedAt: Date().addingTimeInterval(3600))]
        #expect(LibrarySnapshot.merge(lib.snapshot, later).recents.contains { $0.host == "later" })
    }

    @Test func connectingDoesNotOverrideAnotherDevicesEdit() throws {
        let lib = Library(fileURL: nil)
        let s = SavedScreen(name: "A", host: "a")
        lib.upsert(s)
        let before = try #require(lib.screen(id: s.id)).modifiedAt
        lib.markConnected(s.id)
        #expect(lib.screen(id: s.id)?.modifiedAt == before)
    }

    @Test func importIsRefusedWhileReadOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("farsight-r3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Library.json")
        try Data(#"{"version": 99}"#.utf8).write(to: url)
        let lib = Library(fileURL: url)
        let export = try Library(fileURL: nil).exportJSON()
        #expect(throws: (any Error).self) { try lib.importJSON(export) }
    }
}

@Suite struct RoundThreeSecurityTests {
    @Test func unsavedSSHIgnoresTheUsersConfig() {
        var o = SSHTunnel.Options(sshHost: "gw.example", username: "me")
        o.restrictIdentities = true
        let args = SSHTunnel(options: o).arguments(socketPath: "/tmp/s", keyPath: nil)
        #expect(Array(args.prefix(2)) == ["-F", "none"])
        let saved = SSHTunnel(options: SSHTunnel.Options(sshHost: "gw.example", username: "me"))
            .arguments(socketPath: "/tmp/s", keyPath: nil)
        #expect(!saved.contains("-F"))
    }

    @Test func serverTextIsSanitized() {
        #expect(ServerText.sanitize("Hi\u{1B}]52;c;ZXZpbA==\u{07} there\n\nfriend", limit: 100) == "Hi]52;c;ZXZpbA== there friend")
        #expect(ServerText.sanitize("\u{202E}gnp.exe", limit: 100) == "gnp.exe")
        #expect(ServerText.sanitize(String(repeating: "a", count: 10), limit: 4) == "aaaa…")
        let refused = ConnectionErrorCopy.describe(RFBError.serverRefused("Your password expired,\nenter it"), name: "Studio")
        #expect(refused.contains("Message from Studio:") && !refused.contains("\n"))
    }

    @Test func encryptionWarningSkipsLocalAndTailscale() {
        for host in ["studio.local", "192.168.1.5", "10.0.0.2", "100.101.102.103", "mac.tail1234.ts.net", "fe80::1"] {
            #expect(!NetworkLocality.needsEncryptionWarning(host), "\(host)")
        }
        for host in ["example.com", "203.0.113.4", "2001:db8::1"] {
            #expect(NetworkLocality.needsEncryptionWarning(host), "\(host)")
        }
    }
}
