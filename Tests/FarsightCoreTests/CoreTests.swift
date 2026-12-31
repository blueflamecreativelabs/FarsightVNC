import Foundation
import Testing
import FarsightRFB
@testable import FarsightCore

@Suite struct ConnectionURLTests {
    @Test func vncURLWithCredentialsAndPort() throws {
        let u = try #require(ConnectionURL(string: "vnc://bill:s%20cret@192.168.1.14:5801"))
        #expect(u.kind == .vnc)
        #expect(u.host == "192.168.1.14" && u.port == 5801)
        #expect(u.username == "bill" && u.password == "s cret")
    }

    @Test func sshURLWithOptions() throws {
        let u = try #require(ConnectionURL(string: "ssh://bill@example.com:222?ssh-key=Work%20Key&observe=true&vnc-port=5901"))
        #expect(u.kind == .ssh && u.port == 222)
        #expect(u.sshKeyName == "Work Key")
        #expect(u.observe && !u.guest)
        #expect(u.vncPort == 5901)
    }

    @Test func savedScreenURL() throws {
        let u = try #require(ConnectionURL(string: "farsight://Johns-MacBook-Pro.local?guest=true"))
        #expect(u.kind == .saved && u.host == "Johns-MacBook-Pro.local" && u.guest)
    }

    @Test func rejectsOtherSchemes() {
        #expect(ConnectionURL(string: "https://example.com") == nil)
        #expect(ConnectionURL(string: "vnc://") == nil)
    }

    @Test func quickConnectInputs() {
        #expect(ConnectionURL.parseQuickConnect("10.0.1.10")?.host == "10.0.1.10")
        #expect(ConnectionURL.parseQuickConnect(" mini.local:5901 ")?.port == 5901)
        #expect(ConnectionURL.parseQuickConnect("ssh://me@host")?.kind == .ssh)
        #expect(ConnectionURL.parseQuickConnect("") == nil)
    }

    @Test func shareURLNeverContainsPassword() throws {
        var s = SavedScreen(name: "Mini", host: "mini.local", port: 5901)
        s.username = "me"
        let url = try #require(ConnectionURL.url(for: s, observe: true))
        #expect(url.absoluteString == "vnc://me@mini.local:5901?observe=true")
        s.ssh.enabled = true; s.ssh.username = "admin"; s.ssh.keyName = "k"
        #expect(ConnectionURL.url(for: s)?.absoluteString == "ssh://admin@mini.local?ssh-key=k&vnc-port=5901")
    }
}

@Suite struct PolicyTests {
    @Test func locality() {
        for h in ["192.168.1.2", "10.1.2.3", "172.20.0.1", "mini.local", "localhost", "nas", "fe80::1", "169.254.3.3"] {
            #expect(NetworkLocality.isLocal(h), "\(h) should be local")
        }
        for h in ["8.8.8.8", "100.101.1.2", "example.com", "172.32.0.1", "2001:db8::1"] {
            #expect(!NetworkLocality.isLocal(h), "\(h) should be remote")
        }
    }

    @Test func qualityOnlyWhenRemote() {
        var s = SavedScreen(name: "x", host: "192.168.0.2")
        s.qualityMode = .onlyWhenRemote
        s.colorQuality = .high
        let local = QualityPolicy.configuration(for: s)
        #expect(local.jpegQuality == 8 && local.compressionLevel == 1)
        let remote = QualityPolicy.configuration(for: s, host: "example.com")
        #expect(remote.jpegQuality == 6 && remote.compressionLevel == 9)
    }

    @Test func losslessPrefersZRLE() {
        var s = SavedScreen(name: "x", host: "10.0.0.2")
        s.qualityMode = .never
        s.colorQuality = .lossless
        let c = QualityPolicy.configuration(for: s)
        #expect(c.jpegQuality == nil)
        #expect(c.encodings.first == .copyRect && c.encodings[1] == .zrle)
    }

    /// Saved computers pin their auth method; ad-hoc connections accept what the server offers.
    @Test func securityIsPinnedForSavedComputers() {
        var s = SavedScreen(name: "x", host: "h")
        s.authMethod = .macUser
        #expect(QualityPolicy.configuration(for: s).allowedSecurityTypes == [.appleRemoteDesktop])
        s.authMethod = .none
        #expect(QualityPolicy.configuration(for: s).allowedSecurityTypes == [.none])
        #expect(QualityPolicy.configuration(for: s, pinSecurity: false).allowedSecurityTypes == Set(SecurityType.allCases))
    }

    @Test func losslessStaysLosslessWhenReducing() {
        var s = SavedScreen(name: "x", host: "8.8.8.8")
        s.colorQuality = .lossless
        s.qualityMode = .always
        #expect(QualityPolicy.configuration(for: s).jpegQuality == nil)
    }
}

@MainActor @Suite struct LibraryTests {
    func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("farsight-test-\(UUID().uuidString).json")
    }

    @Test func persistsAcrossInstances() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let lib = Library(fileURL: url)
        let group = ScreenGroup(name: "Office")
        lib.addGroup(group)
        var s = SavedScreen(name: "Studio", host: "studio.local")
        s.groupID = group.id
        lib.upsert(s)
        lib.addRecent(host: "1.2.3.4", port: 5900, username: nil)

        let reloaded = Library(fileURL: url)
        #expect(reloaded.screens.map(\.id) == [s.id])
        #expect(reloaded.screens.first?.host == "studio.local")
        #expect(reloaded.groups.map(\.name) == ["Office"])
        #expect(reloaded.recents.first?.host == "1.2.3.4")
        #expect(reloaded.screens(in: group).count == 1)
    }

    @Test func deletingGroupUngroupsScreens() {
        let lib = Library(fileURL: nil)
        let g = ScreenGroup(name: "Clients")
        lib.addGroup(g)
        var s = SavedScreen(name: "A", host: "a"); s.groupID = g.id
        lib.upsert(s)
        lib.deleteGroup(g.id)
        #expect(lib.screens.first?.groupID == nil)
        #expect(lib.screens(in: nil).count == 1)
    }

    @Test func searchAndFavoritesOrdering() {
        let lib = Library(fileURL: nil)
        var a = SavedScreen(name: "Zeta", host: "z.example"); a.isFavorite = true
        var b = SavedScreen(name: "alpha", host: "a.example"); b.tags = ["render"]
        lib.upsert(a); lib.upsert(b)
        #expect(lib.filteredScreens.map(\.name) == ["Zeta", "alpha"])
        lib.searchText = "rend"
        #expect(lib.filteredScreens.map(\.name) == ["alpha"])
        #expect(lib.screen(matching: "ZETA")?.id == a.id)
        #expect(lib.screen(matching: "a.example")?.id == b.id)
    }

    @Test func recentsAreDedupedAndCapped() {
        let lib = Library(fileURL: nil)
        for i in 0..<30 { lib.addRecent(host: "h\(i)", port: 5900, username: nil) }
        lib.addRecent(host: "h5", port: 5900, username: nil)
        #expect(lib.recents.count == Library.maxRecents)
        #expect(lib.recents.first?.host == "h5")
        #expect(lib.recents.filter { $0.host == "h5" }.count == 1)
    }

    @Test func importSkipsExisting() throws {
        let lib = Library(fileURL: nil)
        lib.upsert(SavedScreen(name: "A", host: "a"))
        let data = try lib.exportJSON()
        let other = Library(fileURL: nil)
        #expect(try other.importJSON(data) == 1)
        #expect(try other.importJSON(data) == 0)
    }

    @Test func duplicate() {
        let lib = Library(fileURL: nil)
        let s = SavedScreen(name: "A", host: "a")
        lib.upsert(s)
        let copy = lib.duplicate(s.id)
        #expect(copy?.name == "A Copy" && copy?.id != s.id)
        #expect(lib.screens.count == 2)
    }
}

@Suite struct GestureTests {
    let bounds = RFBRect(x: 0, y: 0, width: 1000, height: 800)

    @Test func touchModeTapMovesThenClicks() {
        var g = GestureInterpreter(mode: .touch, platform: .mac, bounds: bounds)
        #expect(g.tap(fingers: 1, at: (100, 200)) == [.move(x: 100, y: 200), .buttons(1), .buttons(0)])
    }

    @Test func trackpadTapClicksInPlace() {
        var g = GestureInterpreter(mode: .trackpad, platform: .mac, bounds: bounds)
        #expect(g.tap(fingers: 1, at: (100, 200)) == [.buttons(1), .buttons(0)])
        #expect(g.cursor.x == 500)
    }

    @Test func multiFingerTaps() {
        var g = GestureInterpreter(mode: .touch, platform: .mac, bounds: bounds)
        #expect(g.tap(fingers: 2, at: (0, 0)) == [.buttons(4), .buttons(0)])   // right
        #expect(g.tap(fingers: 3, at: (0, 0)) == [.buttons(2), .buttons(0)])   // middle
        #expect(g.tap(fingers: 1, at: (5, 5), count: 2).filter { $0 == .buttons(1) }.count == 2)
    }

    @Test func trackpadMovesRelativelyAndClamps() {
        var g = GestureInterpreter(mode: .trackpad, platform: .mac, bounds: bounds)
        g.trackpadSpeed = 1
        _ = g.pan(at: (0, 0), delta: (10, 0))
        #expect(g.cursor.x > 500 && g.cursor.y == 400)
        _ = g.pan(at: (0, 0), delta: (-100_000, -100_000))
        #expect(g.cursor.x == 0 && g.cursor.y == 0)
    }

    @Test func dragHoldsButton() {
        var g = GestureInterpreter(mode: .touch, platform: .mac, bounds: bounds)
        #expect(g.beginDrag(fingers: 2, at: (10, 10)) == [.move(x: 10, y: 10), .buttons(4)])
        #expect(g.drag(at: (20, 20), delta: (10, 10)) == [.move(x: 20, y: 20), .buttons(4)])
        #expect(g.endDrag() == [.buttons(0)])
    }

    @Test func scrollAccumulates() {
        var g = GestureInterpreter(mode: .touch, platform: .mac, bounds: bounds)
        #expect(g.scroll(delta: (0, 10)).isEmpty)
        #expect(g.scroll(delta: (0, 30)) == [.scroll(.up, steps: 2)])
        #expect(g.scroll(delta: (-40, 0)) == [.scroll(.right, steps: 2)])
    }

    @Test func threeFingerSwipesOnlyOnMac() {
        let mac = GestureInterpreter(mode: .touch, platform: .mac, bounds: bounds)
        #expect(mac.threeFingerSwipe(.up) == [.shortcut(.missionControl)])
        let pc = GestureInterpreter(mode: .touch, platform: .windows, bounds: bounds)
        #expect(pc.threeFingerSwipe(.up).isEmpty)
    }

    @Test func edgesAndHotCorners() {
        var g = GestureInterpreter(mode: .touch, platform: .mac, bounds: bounds)
        #expect(g.edgeSwipe(.bottom) == [.move(x: 500, y: 799)])
        #expect(g.hotCorner(.topRight) == [.move(x: 999, y: 0)])
    }
}

@Suite struct MiscTests {
    @Test func wakeOnLANPacket() throws {
        let mac = try #require(WakeOnLAN.parseMAC("A4:83:e7-12:34:56"))
        #expect(mac == [0xA4, 0x83, 0xE7, 0x12, 0x34, 0x56])
        let p = WakeOnLAN.magicPacket(mac: mac)
        #expect(p.count == 102 && p.prefix(6).allSatisfy { $0 == 0xFF })
        #expect(Array(p[96..<102]) == mac)
        #expect(WakeOnLAN.parseMAC("nope") == nil)
    }

    @Test func sshArguments() {
        var o = SSHTunnel.Options(sshHost: "gw.example.com", username: "ops")
        o.sshPort = 2222
        o.targetPort = 5901
        let t = SSHTunnel(options: o)
        let args = t.arguments(socketPath: "/tmp/x/vnc.sock", keyPath: "/tmp/k")
        #expect(args.contains("/tmp/x/vnc.sock:127.0.0.1:5901"))
        #expect(args.contains("BatchMode=yes"))
        #expect(args.contains("StrictHostKeyChecking=yes"))
        #expect(!args.contains("StrictHostKeyChecking=accept-new"))
        #expect(args.contains("ForwardAgent=no") && args.contains("PermitLocalCommand=no"))
        // The destination always follows "--", so it can never be parsed as an option.
        #expect(Array(args.suffix(2)) == ["--", "gw.example.com"])
        #expect(args.contains("2222"))
        var withPassword = o
        withPassword.password = "pw"
        #expect(!SSHTunnel(options: withPassword).arguments(socketPath: "/s", keyPath: nil).contains("BatchMode=yes"))
        #expect(!SSHTunnel(options: withPassword).arguments(socketPath: "/s", keyPath: nil).contains("pw"))
    }

    @Test func sshInputValidation() {
        #expect(SSHValidation.isValidHost("gw.example.com"))
        #expect(SSHValidation.isValidHost("fe80::1%en0"))
        #expect(!SSHValidation.isValidHost("-oProxyCommand=open -a Calculator"))
        #expect(!SSHValidation.isValidHost("host;rm -rf ~"))
        #expect(!SSHValidation.isValidHost("a b"))
        #expect(SSHValidation.isValidUsername("first.last"))
        #expect(!SSHValidation.isValidUsername("-oX"))
        #expect(!SSHValidation.isValidUsername("me$(id)"))
    }

    @Test func scpArgumentsAreHardened() {
        var ssh = SSHTunnelSettings(); ssh.port = 22
        let args = SCPUpload(ssh: ssh, fallbackHost: "h.example", fallbackUsername: "u")
            .arguments(files: [URL(fileURLWithPath: "/tmp/-rf")], keyPath: nil)
        let dash = try! #require(args.firstIndex(of: "--"))
        #expect(args[dash + 1] == "/tmp/-rf" && args.last == "u@h.example:Desktop/")
        #expect(args.contains("StrictHostKeyChecking=yes"))
    }

    /// Hostile links must not reach the ssh command line.
    @Test func hostileLinksAreRejected() {
        #expect(ConnectionURL(string: "ssh://-oProxyCommand=open%20-a%20Calculator") == nil)
        #expect(ConnectionURL(string: "ssh://-oProxyCommand=x@host") == nil)
        #expect(ConnectionURL(string: "vnc://host%0Aevil") == nil)
    }

    @Test func shortcutResolvesCommandKey() {
        let s = RemoteShortcut.spotlight
        #expect(s.resolvedModifiers(.meta) == [KeySym.metaL])
        #expect(s.resolvedModifiers(.superKey) == [KeySym.superL])
        #expect(RemoteShortcut.forDisconnectAction(.lockScreen, platform: .mac) == .lockScreen)
        #expect(RemoteShortcut.forDisconnectAction(.nothing, platform: .mac) == nil)
    }

    @Test func memoryCredentialStore() throws {
        let store = MemoryCredentialStore()
        let id = UUID()
        try store.setPassword("pw", for: id, binding: "a")
        #expect(store.password(for: id, binding: "a") == "pw")
        #expect(store.password(for: id, binding: "b") == nil)
        try store.setSSHKey(Data([1]), named: "b"); try store.setSSHKey(Data([2]), named: "a")
        #expect(store.sshKeyNames() == ["a", "b"])
    }

    @Test func framebufferCropForDisplaySelection() {
        var fb = Framebuffer(width: 4, height: 1)
        fb.blit(RFBRect(x: 0, y: 0, width: 4, height: 1), pixels: [1, 2, 3, 4])
        #expect(fb.cropped(to: RFBRect(x: 2, y: 0, width: 2, height: 1)).pixels == [3, 4])
    }

    #if canImport(CoreGraphics)
    @Test func framebufferImage() throws {
        let fb = Framebuffer(width: 3, height: 2, fill: 0xFF11_2233)
        let img = try #require(fb.makeCGImage())
        #expect(img.width == 3 && img.height == 2)
    }
    #endif
}

@MainActor @Suite struct LibraryDurabilityTests {
    func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("farsight-dur-\(UUID().uuidString)/Library.json")
    }

    func write(_ text: String, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }

    /// A corrupt file must be preserved and never overwritten by the next mutation.
    @Test func unreadableFileIsBackedUpAndNotOverwritten() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        write("{ this is not json", to: url)
        let lib = Library(fileURL: url)
        guard case .unreadable(let backup) = lib.issue else { Issue.record("expected unreadable"); return }
        #expect(backup.map { FileManager.default.fileExists(atPath: $0.path) } == true)
        lib.addRecent(host: "1.2.3.4", port: 5900, username: nil) // what Quick Connect does
        #expect(try String(contentsOf: url, encoding: .utf8) == "{ this is not json")
    }

    @Test func newerVersionIsReadOnly() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        write(#"{"version": 99, "screens": [{"name": "A", "host": "a.local"}]}"#, to: url)
        let lib = Library(fileURL: url)
        #expect(lib.issue == .newerVersion(99))
        #expect(lib.screens.map(\.name) == ["A"])
        lib.addRecent(host: "x", port: 1, username: nil)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("\"version\": 99"))
    }

    /// Unknown enum values (from a newer build) and one broken entry don't lose the rest.
    @Test func tolerantOfUnknownValuesAndBrokenEntries() {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        write(#"""
        {"version": 2, "screens": [
          {"name": "Future", "host": "f.local", "platform": "amiga", "colorQuality": "hdr"},
          {"name": 42},
          {"name": "Fine", "host": "fine.local"}
        ]}
        """#, to: url)
        let lib = Library(fileURL: url)
        #expect(lib.issue == nil)
        #expect(lib.screens.map(\.name).sorted() == ["Fine", "Future"])
        #expect(lib.screens.first { $0.name == "Future" }?.platform == .mac)
    }

    @Test func mergeKeepsNewestEditAndHonoursDeletes() {
        var a = LibrarySnapshot(), b = LibrarySnapshot()
        var s = SavedScreen(name: "Old", host: "h"); s.modifiedAt = Date(timeIntervalSince1970: 100)
        var newer = s; newer.name = "New"; newer.modifiedAt = Date(timeIntervalSince1970: 200)
        let deleted = SavedScreen(name: "Gone", host: "g")
        a.screens = [s, deleted]
        b.screens = [newer]
        b.tombstones = [deleted.id: Date()]
        let m = LibrarySnapshot.merge(a, b)
        #expect(m.screens.map(\.name) == ["New"])
    }

    @Test func deleteCanBeUndone() {
        let lib = Library(fileURL: nil)
        let s = SavedScreen(name: "A", host: "a")
        lib.upsert(s)
        let removed = lib.delete(s.id)
        #expect(lib.screens.isEmpty)
        lib.restore(removed!)
        #expect(lib.screens.map(\.id) == [s.id])
    }
}

@Suite struct VersionTests {
    @Test func versionMatchesVersionFile() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = try String(contentsOf: root.appendingPathComponent("VERSION"), encoding: .utf8)
        #expect(file.trimmingCharacters(in: .whitespacesAndNewlines) == FarsightVersion.string)
    }
}
