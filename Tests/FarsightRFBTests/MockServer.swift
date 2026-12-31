import Foundation
@testable import FarsightRFB

/// An in-memory transport that replays scripted server bytes and records client bytes.
///
/// By default the peer "hangs up" when the script runs out. With `holdOpen`, `receive` blocks
/// instead (like a quiet server), until `close()` — so tests can keep the session alive.
actor ScriptedTransport: RFBTransport {
    private var inbound: [UInt8]
    private(set) var outbound: [UInt8] = []
    private let holdOpen: Bool
    private(set) var closed = false

    init(_ script: [UInt8], holdOpen: Bool = false) {
        inbound = script
        self.holdOpen = holdOpen
    }

    func receive(maxLength: Int) async throws -> Data {
        while inbound.isEmpty && holdOpen && !closed {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        guard !inbound.isEmpty, !closed else { return Data() }
        let n = min(maxLength, inbound.count)
        defer { inbound.removeFirst(n) }
        return Data(inbound.prefix(n))
    }

    func feed(_ bytes: [UInt8]) { inbound += bytes }
    func send(_ data: Data) async throws { outbound.append(contentsOf: data) }
    func close() async { closed = true }
}

/// Builds server-to-client byte sequences.
struct ServerScript {
    var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: Int) { bytes += [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    mutating func u32(_ v: UInt32) { bytes += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    mutating func s32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func raw(_ b: [UInt8]) { bytes += b }
    mutating func text(_ s: String) { bytes += Array(s.utf8) }
    /// A 32bpp little-endian pixel as the client negotiates it.
    mutating func pixel(_ rgb: UInt32) { bytes += [UInt8(rgb & 0xFF), UInt8(rgb >> 8 & 0xFF), UInt8(rgb >> 16 & 0xFF), 0] }

    /// "RFB 003.008", security None, ServerInit.
    static func greeting(width: Int, height: Int, name: String = "test") -> ServerScript {
        var s = ServerScript()
        s.text("RFB 003.008\n")
        s.u8(1); s.u8(1)   // one type: None
        s.u32(0)           // SecurityResult OK
        s.u16(width); s.u16(height)
        s.raw([32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        s.u32(UInt32(name.utf8.count)); s.text(name)
        return s
    }

    mutating func beginUpdate(rects: Int) { u8(0); u8(0); u16(rects) }
    mutating func rectHeader(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ enc: RFBEncoding) {
        u16(x); u16(y); u16(w); u16(h); s32(enc.rawValue)
    }
}

/// Runs a client against a script and returns the framebuffer after the first update.
func firstFrame(_ script: ServerScript) async throws -> Framebuffer {
    let client = RFBClient(transport: ScriptedTransport(script.bytes))
    try await client.start()
    for await event in client.events {
        if case .frameReady = event, let f = client.frames.take() { return f.framebuffer }
        if case .disconnected(let e) = event {
            if let f = client.frames.take() { return f.framebuffer }
            throw e ?? RFBError.closed
        }
    }
    throw RFBError.closed
}

/// Runs the whole script and returns the last frame plus how the session ended.
func finalFrame(_ client: RFBClient) async -> (frame: Framebuffer?, error: RFBError?) {
    var latest: Framebuffer?
    for await event in client.events {
        if case .frameReady = event, let f = client.frames.take() { latest = f.framebuffer }
        if case .disconnected(let e) = event {
            if let f = client.frames.take() { latest = f.framebuffer }
            return (latest, e)
        }
    }
    return (latest, nil)
}

import CZlib

/// A streaming deflater that sync-flushes per chunk, as VNC servers do per rectangle.
final class SyncDeflater {
    private let s = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    init() {
        s.initialize(to: z_stream())
        deflateInit_(s, Z_DEFAULT_COMPRESSION, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
    }
    deinit { deflateEnd(s); s.deallocate() }

    func chunk(_ input: [UInt8]) -> [UInt8] {
        var input = input
        var out = [UInt8](repeating: 0, count: input.count + 1024)
        let n: Int = input.withUnsafeMutableBufferPointer { inBuf in
            out.withUnsafeMutableBufferPointer { outBuf in
                s.pointee.next_in = inBuf.baseAddress; s.pointee.avail_in = uInt(inBuf.count)
                s.pointee.next_out = outBuf.baseAddress; s.pointee.avail_out = uInt(outBuf.count)
                deflate(s, Z_SYNC_FLUSH)
                return outBuf.count - Int(s.pointee.avail_out)
            }
        }
        return Array(out.prefix(n))
    }
}
