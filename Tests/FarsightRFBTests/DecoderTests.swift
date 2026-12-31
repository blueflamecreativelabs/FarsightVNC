import Foundation
import Testing
@testable import FarsightRFB

@Suite struct DecoderTests {
    let red: UInt32 = 0xFF0000, green: UInt32 = 0x00FF00, blue: UInt32 = 0x0000FF

    @Test func rawRectangle() async throws {
        var s = ServerScript.greeting(width: 2, height: 2)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 0, 2, 2, .raw)
        for c in [red, green, blue, red] { s.pixel(c) }
        let fb = try await firstFrame(s)
        #expect(fb.pixels == [red, green, blue, red].map { $0 | 0xFF00_0000 })
    }

    @Test func rreRectangle() async throws {
        var s = ServerScript.greeting(width: 4, height: 4)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 0, 4, 4, .rre)
        s.u32(1); s.pixel(blue)
        s.pixel(red); s.u16(1); s.u16(1); s.u16(2); s.u16(2)
        let fb = try await firstFrame(s)
        #expect(fb[0, 0] == 0xFF00_00FF)
        #expect(fb[1, 1] == 0xFFFF_0000 && fb[2, 2] == 0xFFFF_0000)
        #expect(fb[3, 3] == 0xFF00_00FF)
    }

    @Test func hextileWithSubrects() async throws {
        var s = ServerScript.greeting(width: 20, height: 4)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 0, 20, 4, .hextile)
        // Tile 1 (16x4): background green, foreground red, one subrect at (2,1) 3x2.
        s.u8(2 | 4 | 8); s.pixel(green); s.pixel(red); s.u8(1); s.u8(0x21); s.u8(0x21)
        // Tile 2 (4x4): no flags → reuse green background.
        s.u8(0)
        let fb = try await firstFrame(s)
        #expect(fb[0, 0] == 0xFF00_FF00)
        #expect(fb[2, 1] == 0xFFFF_0000 && fb[4, 2] == 0xFFFF_0000)
        #expect(fb[5, 2] == 0xFF00_FF00)
        #expect(fb[18, 3] == 0xFF00_FF00)
    }

    @Test func copyRectHandlesOverlap() {
        var fb = Framebuffer(width: 4, height: 1)
        fb.blit(RFBRect(x: 0, y: 0, width: 4, height: 1), pixels: [1, 2, 3, 4])
        fb.copy(from: 0, 0, to: RFBRect(x: 1, y: 0, width: 3, height: 1))
        #expect(fb.pixels == [1, 1, 2, 3])
    }

    @Test func zrleSolidAndPalette() async throws {
        var payload: [UInt8] = []
        // Tile 1 of rect A: solid blue (CPIXEL is B,G,R).
        payload += [1, 0xFF, 0x00, 0x00]
        // Rect B tile: 2-colour packed palette, 4x1: pattern 1,0,1,0.
        payload += [2, 0x00, 0x00, 0xFF, 0x00, 0xFF, 0x00, 0b1010_0000]
        // One zlib stream shared by two rectangles, sync-flushed between them.
        let deflater = SyncDeflater()
        let a = deflater.chunk(Array(payload.prefix(4)))
        let b = deflater.chunk(Array(payload.suffix(from: 4)))
        var s = ServerScript.greeting(width: 4, height: 2)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 0, 4, 1, .zrle)
        s.u32(UInt32(a.count)); s.raw(a)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 1, 4, 1, .zrle)
        s.u32(UInt32(b.count)); s.raw(b)

        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        let fb = try #require(await finalFrame(client).frame)
        #expect(fb[0, 0] == 0xFF00_00FF && fb[3, 0] == 0xFF00_00FF)
        #expect(fb[0, 1] == 0xFF00_FF00 && fb[1, 1] == 0xFFFF_0000 && fb[2, 1] == 0xFF00_FF00)
    }

    @Test func zrlePlainRLE() throws {
        let d = RectDecoder(width: 3, height: 1)
        var r = ZRLEReader(bytes: [128, 0x00, 0x00, 0xFF, 1, 0xFF, 0x00, 0x00, 0])
        // A 3-pixel tile: two red then one blue.
        try reflectDecodeTile(d, RFBRect(x: 0, y: 0, width: 3, height: 1), &r)
        #expect(d.framebuffer.pixels == [0xFFFF_0000, 0xFFFF_0000, 0xFF00_00FF])
    }

    @Test func tightFillAndPalette() async throws {
        var s = ServerScript.greeting(width: 8, height: 2)
        s.beginUpdate(rects: 2)
        s.rectHeader(0, 0, 8, 1, .tight)
        s.u8(0x80); s.raw([0x12, 0x34, 0x56])       // fill, RGB order
        s.rectHeader(0, 1, 8, 1, .tight)
        s.u8(0x40); s.u8(1); s.u8(1)                 // basic, explicit filter=palette, 2 colours
        s.raw([255, 0, 0, 0, 0, 255])                // red, blue
        s.u8(0b1100_0011)                             // 1 byte of 1-bit data (<12 bytes: uncompressed)
        let fb = try await firstFrame(s)
        #expect(fb[0, 0] == 0xFF12_3456 && fb[7, 0] == 0xFF12_3456)
        #expect(fb[0, 1] == 0xFF00_00FF && fb[2, 1] == 0xFFFF_0000 && fb[7, 1] == 0xFF00_00FF)
    }

    @Test func tightCompressedCopy() async throws {
        let w = 4, h = 2
        var raw: [UInt8] = []
        for i in 0..<(w * h) { raw += [UInt8(i * 10), UInt8(i * 20), UInt8(i * 30)] }
        let z = Deflate.compress(raw)
        var s = ServerScript.greeting(width: w, height: h)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 0, w, h, .tight)
        s.u8(0x00)                    // basic, stream 0, no filter → copy
        s.u8(UInt8(z.count))          // compact length (< 128)
        s.raw(z)
        let fb = try await firstFrame(s)
        #expect(fb[1, 0] == RectDecoder.rgb(10, 20, 30))
        #expect(fb[3, 1] == RectDecoder.rgb(70, 140, 210))
    }

    @Test func gradientFilter() {
        // A constant image encodes as the value at (0,0) and zeros elsewhere (residuals).
        var d = [UInt8](repeating: 0, count: 2 * 2 * 3)
        d[0] = 10; d[1] = 20; d[2] = 30
        let px = RectDecoder.gradient(d, width: 2, height: 2)
        #expect(px.allSatisfy { $0 == RectDecoder.rgb(10, 20, 30) })
    }

    @Test func extendedDesktopSizeResizesAndReportsScreens() async throws {
        var s = ServerScript.greeting(width: 10, height: 10)
        s.beginUpdate(rects: 2)
        s.rectHeader(0, 0, 3840, 1080, .extendedDesktopSize)
        s.u8(2); s.raw([0, 0, 0])
        s.u32(1); s.u16(0); s.u16(0); s.u16(1920); s.u16(1080); s.u32(0)
        s.u32(2); s.u16(1920); s.u16(0); s.u16(1920); s.u16(1080); s.u32(0)
        s.rectHeader(0, 0, 1, 1, .raw); s.pixel(red)

        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        var screens: [RemoteScreen] = []
        var resized = false
        for await e in client.events {
            switch e {
            case .screensChanged(let list): screens = list
            case .framebufferResized(let w, let h): resized = (w == 3840 && h == 1080)
            case .frameReady: break
            default: continue
            }
            if case .frameReady = e { break }
        }
        #expect(resized)
        #expect(screens.map(\.frame.x) == [0, 1920])
        #expect(await client.canResizeDesktop)
    }

    @Test func cursorShape() async throws {
        var s = ServerScript.greeting(width: 2, height: 2)
        s.beginUpdate(rects: 1)
        s.rectHeader(1, 0, 2, 1, .cursor)   // hotspot (1,0), 2x1
        s.pixel(red); s.pixel(blue)
        s.u8(0b1000_0000)                    // only the first pixel is opaque
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        for await e in client.events {
            if case .cursorChanged(let c) = e {
                #expect(c.hotspotX == 1)
                #expect(c.pixels == [0xFFFF_0000, 0])
                return
            }
        }
        Issue.record("No cursor event")
    }

    @Test func latin1Clipboard() async throws {
        var s = ServerScript.greeting(width: 1, height: 1)
        s.u8(3); s.raw([0, 0, 0]); s.u32(5); s.raw([0x63, 0x61, 0x66, 0xE9, 0x21]) // "café!"
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        for await e in client.events {
            if case .clipboard(let text) = e { #expect(text == "café!"); return }
        }
        Issue.record("No clipboard event")
    }

    @Test func extendedClipboardProvide() async throws {
        let text = Array("héllo\r\nwörld".utf8) + [0]
        var body: [UInt8] = [UInt8(text.count >> 24), UInt8(text.count >> 16 & 0xFF), UInt8(text.count >> 8 & 0xFF), UInt8(text.count & 0xFF)]
        body += text
        let z = Deflate.compress(body)
        var s = ServerScript.greeting(width: 1, height: 1)
        s.u8(3); s.raw([0, 0, 0]); s.s32(-Int32(z.count + 4)); s.u32(1 << 28 | 1); s.raw(z)
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        for await e in client.events {
            if case .clipboard(let t) = e { #expect(t == "héllo\nwörld"); return }
        }
        Issue.record("No clipboard event")
    }

    @Test func viewOnlyDropsInput() async throws {
        // holdOpen keeps the session alive, so `!closed` can't make the sends no-ops by accident.
        let transport = ScriptedTransport(ServerScript.greeting(width: 1, height: 1).bytes, holdOpen: true)
        var cfg = RFBConfiguration(); cfg.viewOnly = true
        let client = RFBClient(transport: transport, configuration: cfg)
        try await client.start()
        try await Task.sleep(nanoseconds: 50_000_000) // let the receive loop settle
        let before = await transport.outbound.count
        await client.sendKey(KeySym.returnKey, down: true)
        await client.tapKey(0x61, modifiers: [KeySym.shiftL])
        await client.type("hi")
        await client.sendPointer(x: 1, y: 1, buttons: 1)
        await client.scroll(.down, x: 0, y: 0)
        await client.sendClipboard("x")
        #expect(await transport.outbound.count == before)
        await client.disconnect()
    }

    /// Control check for the test above: the same calls with input enabled do reach the wire.
    @Test func inputIsSentWhenNotViewOnly() async throws {
        let transport = ScriptedTransport(ServerScript.greeting(width: 1, height: 1).bytes, holdOpen: true)
        let client = RFBClient(transport: transport)
        try await client.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        let before = await transport.outbound.count
        await client.tapKey(0x61, modifiers: [KeySym.shiftL])
        await client.sendPointer(x: 1, y: 1, buttons: 1)
        let sent = Array(await transport.outbound[before...])
        // Shift↓ a↓ a↑ Shift↑ as four contiguous KeyEvents, then one PointerEvent.
        #expect(sent.count == 4 * 8 + 6)
        #expect(stride(from: 0, to: 32, by: 8).map { sent[$0] } == [4, 4, 4, 4])
        #expect(stride(from: 0, to: 32, by: 8).map { sent[$0 + 1] } == [1, 1, 0, 0])
        #expect(sent[32] == 5)
        await client.disconnect()
    }

    /// Scrolling must keep a button that is held *at the time* (e.g. during a drag) and must
    /// not resurrect one released earlier.
    @Test func scrollPreservesCurrentButtons() async throws {
        let transport = ScriptedTransport(ServerScript.greeting(width: 1, height: 1).bytes, holdOpen: true)
        let client = RFBClient(transport: transport)
        try await client.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        await client.sendPointer(x: 0, y: 0, buttons: 1)
        await client.sendPointer(x: 0, y: 0, buttons: 0)
        let before = await transport.outbound.count
        await client.scroll(.down, x: 0, y: 0, steps: 2)
        let sent = Array(await transport.outbound[before...])
        #expect(sent.count == 4 * 6)
        #expect(stride(from: 1, to: 24, by: 6).map { sent[$0] } == [16, 0, 16, 0])
        await client.disconnect()
    }

    // MARK: - Hostile-server regressions (each of these used to crash or exhaust memory)

    /// LastRect with an open-ended rectangle count used to overflow `Int` and trap.
    @Test func lastRectTerminatesOpenEndedUpdate() async throws {
        var s = ServerScript.greeting(width: 2, height: 1)
        s.beginUpdate(rects: 0xFFFF)
        s.rectHeader(0, 0, 1, 1, .raw); s.pixel(red)
        s.rectHeader(0, 0, 0, 0, .lastRect)
        s.beginUpdate(rects: 1)
        s.rectHeader(1, 0, 1, 1, .raw); s.pixel(blue)
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        let result = await finalFrame(client)
        let fb = try #require(result.frame)
        #expect(fb[0, 0] == 0xFFFF_0000 && fb[1, 0] == 0xFF00_00FF)
        #expect(result.error == .closed)
    }

    /// A rectangle larger than the desktop used to make the inflater allocate ~12 GB.
    @Test func oversizedRectangleIsRejected() async throws {
        var s = ServerScript.greeting(width: 4, height: 4)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 0, 65535, 65535, .tight)
        s.u8(0x00); s.u8(10); s.raw([UInt8](repeating: 0, count: 10))
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        guard case .protocolViolation = await finalFrame(client).error else {
            Issue.record("expected protocol violation"); return
        }
    }

    /// DesktopSize 65535×65535 used to allocate a 17 GB framebuffer.
    @Test func hugeDesktopSizeIsRejected() async throws {
        var s = ServerScript.greeting(width: 4, height: 4)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 0, 65535, 65535, .desktopSize)
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        guard case .protocolViolation = await finalFrame(client).error else {
            Issue.record("expected protocol violation"); return
        }
    }

    @Test func hugeServerInitIsRejected() async {
        let s = ServerScript.greeting(width: 65535, height: 65535)
        await #expect(throws: RFBError.self) {
            try await RFBClient(transport: ScriptedTransport(s.bytes)).start()
        }
    }

    /// A clipboard "provide" that inflates far past the advertised 10 MB limit is a zip bomb.
    @Test func clipboardZipBombIsRejected() async throws {
        let body = [UInt8](repeating: 0, count: 12 << 20)
        let z = Deflate.compress(body)
        #expect(z.count < 64 << 10)
        var s = ServerScript.greeting(width: 1, height: 1)
        s.u8(3); s.raw([0, 0, 0]); s.s32(-Int32(z.count + 4)); s.u32(1 << 28 | 1); s.raw(z)
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        guard case .protocolViolation = await finalFrame(client).error else {
            Issue.record("expected protocol violation"); return
        }
    }

    /// Oversized plain cut-text is drained and ignored, not buffered.
    @Test func oversizedCutTextIsIgnored() async throws {
        var s = ServerScript.greeting(width: 1, height: 1)
        s.u8(3); s.raw([0, 0, 0]); s.u32(UInt32(RFBLimits.maxClipboardBytes + 1))
        s.raw([UInt8](repeating: 0x41, count: RFBLimits.maxClipboardBytes + 1))
        s.u8(2) // Bell afterwards proves the stream stayed in sync
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        var sawClipboard = false, sawBell = false
        for await e in client.events {
            if case .clipboard = e { sawClipboard = true }
            if case .bell = e { sawBell = true }
            if case .disconnected = e { break }
        }
        #expect(!sawClipboard && sawBell)
    }

    @Test func oversizedCursorIsRejected() async throws {
        var s = ServerScript.greeting(width: 1, height: 1)
        s.beginUpdate(rects: 1)
        s.rectHeader(0, 0, 4096, 4096, .cursor)
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        guard case .protocolViolation = await finalFrame(client).error else {
            Issue.record("expected protocol violation"); return
        }
    }

    /// A slow consumer coalesces frames instead of queueing a framebuffer per update.
    @Test func framesCoalesceForSlowConsumer() async throws {
        var s = ServerScript.greeting(width: 4, height: 1)
        for x in 0..<4 { s.beginUpdate(rects: 1); s.rectHeader(x, 0, 1, 1, .raw); s.pixel(red) }
        let client = RFBClient(transport: ScriptedTransport(s.bytes))
        try await client.start()
        var ready = 0
        for await e in client.events {
            if case .frameReady = e { ready += 1 }
            if case .disconnected = e { break }
        }
        let f = try #require(client.frames.take())
        #expect(ready == 1)
        #expect(f.dirty == RFBRect(x: 0, y: 0, width: 4, height: 1))
        #expect((0..<4).allSatisfy { f.framebuffer[$0, 0] == 0xFFFF_0000 })
    }

    @Test func keysymMapping() {
        #expect(KeySym.forScalar("a") == 0x61)
        #expect(KeySym.forScalar("é") == 0xE9)
        #expect(KeySym.forScalar("€") == 0x0100_20AC)
        #expect(KeySym.forScalar("\n") == KeySym.returnKey)
        #expect(KeySym.function(12) == 0xFFC9)
    }
}

/// Bridges into the private tile decoder through a 1-rect ZRLE payload.
func reflectDecodeTile(_ d: RectDecoder, _ tile: RFBRect, _ r: inout ZRLEReader) throws {
    try d.decodeZRLETileForTesting(tile, &r)
}

#if canImport(ImageIO)
import ImageIO
import CoreGraphics

@Suite struct TightJPEGHardeningTests {
    static func encode(_ type: String, width: Int, height: Int) -> [UInt8] {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data as CFMutableData, type as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return [UInt8](data as Data)
    }

    @Test func acceptsJPEGOfTheRectangleSize() {
        let px = RectDecoder.decodeJPEG(Self.encode("public.jpeg", width: 8, height: 4), width: 8, height: 4)
        #expect(px?.count == 32)
    }

    @Test func rejectsOtherFormatsAndWrongSizes() {
        #expect(RectDecoder.decodeJPEG(Self.encode("public.png", width: 8, height: 4), width: 8, height: 4) == nil)
        #expect(RectDecoder.decodeJPEG(Self.encode("public.jpeg", width: 16, height: 16), width: 8, height: 4) == nil)
        #expect(RectDecoder.decodeJPEG([0xFF, 0xD8], width: 1, height: 1) == nil)
    }
}
#endif
