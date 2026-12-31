// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Buffered, big-endian reader over an `RFBTransport`.
///
/// Concurrency contract: a `ByteStream` is owned by exactly one reader at a time — the
/// `RFBClient` handshake, then its receive loop. Its methods are `nonisolated async`, so they
/// run off the actor; nothing else (including other `RFBClient` methods) may touch it. That
/// invariant is what makes `@unchecked Sendable` sound here, and `RFBClient` keeps every
/// value it needs elsewhere (byte counts, framebuffer bounds) in its own actor state.
final class ByteStream: @unchecked Sendable {
    /// Largest single read we will buffer. Every legitimate RFB field is far smaller once
    /// rectangles are clipped to the framebuffer; this stops a hostile length field from
    /// forcing a multi-gigabyte allocation.
    static let maxRead = 128 << 20
    private let transport: RFBTransport
    private var buffer = [UInt8]()
    private var offset = 0
    /// Total bytes consumed, used for bandwidth statistics.
    private(set) var bytesRead: Int = 0

    init(transport: RFBTransport) {
        self.transport = transport
    }

    private var available: Int { buffer.count - offset }

    private func fill(atLeast n: Int) async throws {
        while available < n {
            let chunk = try await transport.receive(maxLength: max(65_536, n - available))
            if chunk.isEmpty { throw RFBError.closed }
            if offset > 0 && offset == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                offset = 0
            } else if offset > 1 << 20 {
                buffer.removeFirst(offset)
                offset = 0
            }
            buffer.append(contentsOf: chunk)
        }
    }

    func read(_ n: Int) async throws -> [UInt8] {
        guard n > 0 else { return [] }
        guard n <= Self.maxRead else { throw RFBError.protocolViolation("Field of \(n) bytes exceeds limit") }
        try await fill(atLeast: n)
        let out = Array(buffer[offset..<offset + n])
        offset += n
        bytesRead += n
        return out
    }

    /// Discards `n` bytes without buffering them all at once.
    func skip(_ n: Int) async throws {
        var remaining = n
        while remaining > 0 {
            let step = min(remaining, 1 << 20)
            try await fill(atLeast: step)
            offset += step
            bytesRead += step
            remaining -= step
        }
    }

    func u8() async throws -> UInt8 {
        try await fill(atLeast: 1)
        let v = buffer[offset]
        offset += 1
        bytesRead += 1
        return v
    }

    func u16() async throws -> UInt16 {
        let b = try await read(2)
        return UInt16(b[0]) << 8 | UInt16(b[1])
    }

    func u32() async throws -> UInt32 {
        let b = try await read(4)
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    func s32() async throws -> Int32 { Int32(bitPattern: try await u32()) }

    /// Reads `count` 32bpp little-endian pixels (the format FarsightRFB always negotiates).
    func pixels(_ count: Int) async throws -> [UInt32] {
        guard count > 0 else { return [] }
        guard count <= Self.maxRead / 4 else { throw RFBError.protocolViolation("Pixel run of \(count) exceeds limit") }
        try await fill(atLeast: count * 4)
        // Decode straight out of the receive buffer: no intermediate byte array.
        let out = [UInt32](unsafeUninitializedCapacity: count) { dst, initialized in
            buffer.withUnsafeBytes { raw in
                let base = offset
                for i in 0..<count {
                    dst[i] = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: base + i * 4, as: UInt32.self)) | 0xFF00_0000
                }
            }
            initialized = count
        }
        offset += count * 4
        bytesRead += count * 4
        return out
    }

    func pixel() async throws -> UInt32 { try await pixels(1)[0] }

    func string(length: Int) async throws -> String {
        let b = try await read(length)
        return String(decoding: b, as: UTF8.self)
    }
}

/// Big-endian message builder.
struct ByteWriter {
    private(set) var bytes = [UInt8]()

    init(capacity: Int = 32) { bytes.reserveCapacity(capacity) }

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) { bytes.append(UInt8(v >> 8)); bytes.append(UInt8(v & 0xFF)) }
    mutating func u32(_ v: UInt32) {
        bytes.append(UInt8(v >> 24)); bytes.append(UInt8((v >> 16) & 0xFF))
        bytes.append(UInt8((v >> 8) & 0xFF)); bytes.append(UInt8(v & 0xFF))
    }
    mutating func s32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func padding(_ n: Int) { bytes.append(contentsOf: [UInt8](repeating: 0, count: n)) }
    mutating func append(_ b: [UInt8]) { bytes.append(contentsOf: b) }

    var data: Data { Data(bytes) }
}
