// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(ImageIO)
import ImageIO
import CoreGraphics
#endif

/// Per-connection decoding state: the framebuffer plus the persistent zlib streams.
final class RectDecoder: @unchecked Sendable {
    var framebuffer: Framebuffer
    private let zrleStream = Inflater()
    private let zlibStream = Inflater()
    private let tightStreams = [Inflater(), Inflater(), Inflater(), Inflater()]

    init(width: Int, height: Int) {
        framebuffer = Framebuffer(width: width, height: height)
    }

    func decode(_ encoding: RFBEncoding, rect: RFBRect, from s: ByteStream) async throws {
        switch encoding {
        case .raw: try await decodeRaw(rect, s)
        case .copyRect:
            let sx = Int(try await s.u16()), sy = Int(try await s.u16())
            framebuffer.copy(from: sx, sy, to: rect)
        case .rre: try await decodeRRE(rect, s)
        case .hextile: try await decodeHextile(rect, s)
        case .zlib: try await decodeZlib(rect, s)
        case .zrle: try await decodeZRLE(rect, s)
        case .tight: try await decodeTight(rect, s)
        default: throw RFBError.unsupportedEncoding(encoding.rawValue)
        }
    }

    // MARK: Raw / RRE / Hextile

    private func decodeRaw(_ r: RFBRect, _ s: ByteStream) async throws {
        // Read in row bands so huge rectangles don't need one giant allocation.
        let band = max(1, 65_536 / max(1, r.width))
        var y = 0
        while y < r.height {
            let h = min(band, r.height - y)
            let px = try await s.pixels(r.width * h)
            framebuffer.blit(RFBRect(x: r.x, y: r.y + y, width: r.width, height: h), pixels: px)
            y += h
        }
    }

    private func decodeRRE(_ r: RFBRect, _ s: ByteStream) async throws {
        let count = Int(try await s.u32())
        framebuffer.fill(r, color: try await s.pixel())
        for _ in 0..<count {
            let color = try await s.pixel()
            let b = try await s.read(8)
            let sub = RFBRect(x: r.x + Int(UInt16(b[0]) << 8 | UInt16(b[1])),
                              y: r.y + Int(UInt16(b[2]) << 8 | UInt16(b[3])),
                              width: Int(UInt16(b[4]) << 8 | UInt16(b[5])),
                              height: Int(UInt16(b[6]) << 8 | UInt16(b[7])))
            framebuffer.fill(sub.intersection(r), color: color)
        }
    }

    private func decodeHextile(_ r: RFBRect, _ s: ByteStream) async throws {
        var bg: UInt32 = 0xFF00_0000, fg: UInt32 = 0xFFFF_FFFF
        var ty = r.y
        while ty < r.maxY {
            let th = min(16, r.maxY - ty)
            var tx = r.x
            while tx < r.maxX {
                let tw = min(16, r.maxX - tx)
                let tile = RFBRect(x: tx, y: ty, width: tw, height: th)
                let sub = try await s.u8()
                if sub & 1 != 0 {
                    framebuffer.blit(tile, pixels: try await s.pixels(tw * th))
                } else {
                    if sub & 2 != 0 { bg = try await s.pixel() }
                    framebuffer.fill(tile, color: bg)
                    if sub & 4 != 0 { fg = try await s.pixel() }
                    if sub & 8 != 0 {
                        let n = Int(try await s.u8())
                        let coloured = sub & 16 != 0
                        for _ in 0..<n {
                            let color = coloured ? try await s.pixel() : fg
                            let xy = try await s.u8(), wh = try await s.u8()
                            let rect = RFBRect(x: tx + Int(xy >> 4), y: ty + Int(xy & 0xF),
                                               width: Int(wh >> 4) + 1, height: Int(wh & 0xF) + 1)
                            framebuffer.fill(rect.intersection(tile), color: color)
                        }
                    }
                }
                tx += 16
            }
            ty += 16
        }
    }

    private func decodeZlib(_ r: RFBRect, _ s: ByteStream) async throws {
        let len = Int(try await s.u32())
        let data = try zlibStream.inflate(try await s.read(len), expected: r.width * r.height * 4)
        framebuffer.blit(r, pixels: Self.pixels32(data))
    }

    static func pixels32(_ b: [UInt8]) -> [UInt32] {
        let n = b.count / 4
        var out = [UInt32](repeating: 0, count: n)
        for i in 0..<n {
            let o = i * 4
            out[i] = UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | 0xFF00_0000
        }
        return out
    }

    // MARK: ZRLE (RFC 6143 §7.7.6)

    private func decodeZRLE(_ r: RFBRect, _ s: ByteStream) async throws {
        let len = Int(try await s.u32())
        var data = ZRLEReader(bytes: try zrleStream.inflate(try await s.read(len), maxOutput: Self.zrleBound(r)))
        var ty = r.y
        while ty < r.maxY {
            let th = min(64, r.maxY - ty)
            var tx = r.x
            while tx < r.maxX {
                let tw = min(64, r.maxX - tx)
                let tile = RFBRect(x: tx, y: ty, width: tw, height: th)
                try decodeZRLETile(tile, &data)
                tx += 64
            }
            ty += 64
        }
    }

    /// Worst-case inflated size of a ZRLE rectangle: plain RLE with every run of length 1
    /// costs 4 bytes per pixel, plus a subencoding byte and palette (≤ 127 × 3) per tile.
    static func zrleBound(_ r: RFBRect) -> Int {
        let tiles = ((r.width + 63) / 64) * ((r.height + 63) / 64)
        return r.width * r.height * 4 + tiles * 400 + 64
    }

    func decodeZRLETileForTesting(_ tile: RFBRect, _ d: inout ZRLEReader) throws { try decodeZRLETile(tile, &d) }

    private func decodeZRLETile(_ tile: RFBRect, _ d: inout ZRLEReader) throws {
        let sub = try d.u8()
        let count = tile.width * tile.height
        switch sub {
        case 0:
            var px = [UInt32](repeating: 0, count: count)
            for i in 0..<count { px[i] = try d.cpixel() }
            framebuffer.blit(tile, pixels: px)
        case 1:
            framebuffer.fill(tile, color: try d.cpixel())
        case 2...16:
            let palette = try (0..<Int(sub)).map { _ in try d.cpixel() }
            let bits = sub == 2 ? 1 : sub <= 4 ? 2 : 4
            var px = [UInt32](repeating: 0, count: count)
            for row in 0..<tile.height {
                var byte: UInt8 = 0, left = 0
                for col in 0..<tile.width {
                    if left == 0 { byte = try d.u8(); left = 8 }
                    left -= bits
                    let idx = Int(byte >> UInt8(left)) & ((1 << bits) - 1)
                    guard idx < palette.count else { throw RFBError.protocolViolation("ZRLE palette index") }
                    px[row * tile.width + col] = palette[idx]
                }
            }
            framebuffer.blit(tile, pixels: px)
        case 128:
            var px = [UInt32](); px.reserveCapacity(count)
            while px.count < count {
                let c = try d.cpixel()
                let run = try d.runLength()
                px.append(contentsOf: repeatElement(c, count: min(run, count - px.count)))
            }
            framebuffer.blit(tile, pixels: px)
        case 130...255:
            let palette = try (0..<Int(sub - 128)).map { _ in try d.cpixel() }
            var px = [UInt32](); px.reserveCapacity(count)
            while px.count < count {
                let b = try d.u8()
                let idx = Int(b & 0x7F)
                guard idx < palette.count else { throw RFBError.protocolViolation("ZRLE palette index") }
                let run = b & 0x80 != 0 ? try d.runLength() : 1
                px.append(contentsOf: repeatElement(palette[idx], count: min(run, count - px.count)))
            }
            framebuffer.blit(tile, pixels: px)
        default:
            throw RFBError.protocolViolation("Invalid ZRLE subencoding \(sub)")
        }
    }

    // MARK: Tight

    private func decodeTight(_ r: RFBRect, _ s: ByteStream) async throws {
        let control = try await s.u8()
        for i in 0..<4 where control & (1 << i) != 0 { tightStreams[i].reset() }
        let type = control >> 4
        switch type {
        case 0x08: // Fill
            let b = try await s.read(3)
            framebuffer.fill(r, color: Self.rgb(b[0], b[1], b[2]))
        case 0x09: // JPEG
            let len = try await compactLength(s)
            let jpeg = try await s.read(len)
            guard let px = Self.decodeJPEG(jpeg, width: r.width, height: r.height) else {
                throw RFBError.protocolViolation("Could not decode Tight JPEG")
            }
            framebuffer.blit(r, pixels: px)
        case 0x0A:
            throw RFBError.unsupportedEncoding(RFBEncoding.tight.rawValue)
        default: // Basic
            guard type & 0x08 == 0 else { throw RFBError.protocolViolation("Invalid Tight control \(control)") }
            let streamID = Int(type & 0x03)
            var filter: UInt8 = 0
            if type & 0x04 != 0 { filter = try await s.u8() }
            switch filter {
            case 0: // Copy
                let data = try await tightData(s, stream: streamID, size: r.width * r.height * 3)
                var px = [UInt32](repeating: 0, count: r.width * r.height)
                for i in 0..<px.count { px[i] = Self.rgb(data[i * 3], data[i * 3 + 1], data[i * 3 + 2]) }
                framebuffer.blit(r, pixels: px)
            case 1: // Palette
                let n = Int(try await s.u8()) + 1
                let pb = try await s.read(n * 3)
                let palette = (0..<n).map { Self.rgb(pb[$0 * 3], pb[$0 * 3 + 1], pb[$0 * 3 + 2]) }
                var px = [UInt32](repeating: 0, count: r.width * r.height)
                if n == 2 {
                    let rowBytes = (r.width + 7) / 8
                    let data = try await tightData(s, stream: streamID, size: rowBytes * r.height)
                    for y in 0..<r.height {
                        for x in 0..<r.width {
                            let bit = (data[y * rowBytes + x / 8] >> UInt8(7 - x % 8)) & 1
                            px[y * r.width + x] = palette[Int(bit)]
                        }
                    }
                } else {
                    let data = try await tightData(s, stream: streamID, size: r.width * r.height)
                    for i in 0..<px.count { px[i] = palette[min(Int(data[i]), n - 1)] }
                }
                framebuffer.blit(r, pixels: px)
            case 2: // Gradient
                let data = try await tightData(s, stream: streamID, size: r.width * r.height * 3)
                framebuffer.blit(r, pixels: Self.gradient(data, width: r.width, height: r.height))
            default:
                throw RFBError.protocolViolation("Invalid Tight filter \(filter)")
            }
        }
    }

    private func compactLength(_ s: ByteStream) async throws -> Int {
        var len = 0
        for shift in [0, 7, 14] {
            let b = try await s.u8()
            if shift == 14 { len |= Int(b) << 14; break }
            len |= Int(b & 0x7F) << shift
            if b & 0x80 == 0 { break }
        }
        return len
    }

    private func tightData(_ s: ByteStream, stream: Int, size: Int) async throws -> [UInt8] {
        if size < 12 { return try await s.read(size) }
        let len = try await compactLength(s)
        return try tightStreams[stream].inflate(try await s.read(len), expected: size)
    }

    static func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> UInt32 {
        0xFF00_0000 | UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
    }

    static func gradient(_ d: [UInt8], width: Int, height: Int) -> [UInt32] {
        var out = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                for c in 0..<3 {
                    let i = (y * width + x) * 3 + c
                    let left = x > 0 ? Int(out[i - 3]) : 0
                    let up = y > 0 ? Int(out[i - width * 3]) : 0
                    let upLeft = (x > 0 && y > 0) ? Int(out[i - width * 3 - 3]) : 0
                    let predicted = min(max(left + up - upLeft, 0), 255)
                    out[i] = UInt8((predicted + Int(d[i])) & 0xFF)
                }
            }
        }
        return (0..<(width * height)).map { rgb(out[$0 * 3], out[$0 * 3 + 1], out[$0 * 3 + 2]) }
    }

    static func decodeJPEG(_ data: [UInt8], width: Int, height: Int) -> [UInt32]? {
        #if canImport(ImageIO)
        // Tight carries baseline JPEG only. Check the SOI marker and pin the type so ImageIO
        // never routes server bytes to any of its other format parsers.
        guard data.count >= 4, data[0] == 0xFF, data[1] == 0xD8, data[2] == 0xFF else { return nil }
        let options = [kCGImageSourceTypeIdentifierHint: "public.jpeg" as CFString,
                       kCGImageSourceShouldCache: kCFBooleanFalse!] as CFDictionary
        guard let src = CGImageSourceCreateWithData(Data(data) as CFData, options),
              let type = CGImageSourceGetType(src) as String?, type == "public.jpeg",
              CGImageSourceGetCount(src) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              (props[kCGImagePropertyPixelWidth] as? Int) == width,
              (props[kCGImagePropertyPixelHeight] as? Int) == height,
              let image = CGImageSourceCreateImageAtIndex(src, 0, options) else { return nil }
        var px = [UInt32](repeating: 0, count: width * height)
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info)
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? px.map { $0 | 0xFF00_0000 } : nil
        #else
        return nil
        #endif
    }

    // MARK: Cursor pseudo-encoding

    func decodeCursor(_ r: RFBRect, _ s: ByteStream) async throws -> RemoteCursor {
        let px = try await s.pixels(r.width * r.height)
        let rowBytes = (r.width + 7) / 8
        let mask = try await s.read(rowBytes * r.height)
        var out = [UInt32](repeating: 0, count: px.count)
        for y in 0..<r.height {
            for x in 0..<r.width where (mask[y * rowBytes + x / 8] >> UInt8(7 - x % 8)) & 1 == 1 {
                out[y * r.width + x] = px[y * r.width + x] | 0xFF00_0000
            }
        }
        return RemoteCursor(width: r.width, height: r.height, hotspotX: r.x, hotspotY: r.y, pixels: out)
    }
}

/// Synchronous reader over an inflated ZRLE payload.
struct ZRLEReader {
    let bytes: [UInt8]
    var pos = 0

    mutating func u8() throws -> UInt8 {
        guard pos < bytes.count else { throw RFBError.protocolViolation("ZRLE data truncated") }
        defer { pos += 1 }
        return bytes[pos]
    }

    /// 3-byte CPIXEL: the low three bytes of our little-endian 32bpp pixel (B, G, R).
    mutating func cpixel() throws -> UInt32 {
        guard pos + 3 <= bytes.count else { throw RFBError.protocolViolation("ZRLE data truncated") }
        defer { pos += 3 }
        return UInt32(bytes[pos]) | UInt32(bytes[pos + 1]) << 8 | UInt32(bytes[pos + 2]) << 16 | 0xFF00_0000
    }

    mutating func runLength() throws -> Int {
        var run = 1
        while true {
            let b = try u8()
            run += Int(b)
            if b != 255 { return run }
        }
    }
}
