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

    @Test func unauthenticatedServersAreAccepted() {
        var s = SavedScreen(name: "x", host: "h")
        s.authMethod = .vncPassword
        #expect(QualityPolicy.configuration(for: s).allowUnauthenticated)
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
        #expect(reloaded.screens == [s])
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
        let args = t.arguments(localPort: 55000, keyPath: "/tmp/k")
        #expect(args.contains("127.0.0.1:55000:127.0.0.1:5901"))
        #expect(args.contains("BatchMode=yes"))
        #expect(args.last == "ops@gw.example.com")
        #expect(args.contains("2222"))
        var withPassword = o
        withPassword.password = "pw"
        #expect(!SSHTunnel(options: withPassword).arguments(localPort: 1, keyPath: nil).contains("BatchMode=yes"))
        #expect(!SSHTunnel(options: withPassword).arguments(localPort: 1, keyPath: nil).contains("pw"))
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
        try store.setPassword("pw", for: id)
        #expect(store.password(for: id) == "pw")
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
