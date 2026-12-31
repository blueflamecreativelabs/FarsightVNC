// SPDX-License-Identifier: GPL-3.0-or-later
import CZlib

/// A persistent zlib inflate stream. RFB encodings (ZRLE, Zlib, Tight) keep one
/// stream alive for the whole connection, so the dictionary carries across rectangles.
final class Inflater: @unchecked Sendable {
    // zlib stores a back-pointer to the z_stream, so it must never move: heap-allocate it.
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var initialized = false

    init() { stream.initialize(to: z_stream()) }

    deinit {
        if initialized { inflateEnd(stream) }
        stream.deinitialize(count: 1)
        stream.deallocate()
    }

    func reset() {
        if initialized { inflateEnd(stream); initialized = false }
        stream.pointee = z_stream()
    }

    private func ensureInit() throws {
        guard !initialized else { return }
        let rc = inflateInit_(stream, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { throw RFBError.protocolViolation("inflateInit failed (\(rc))") }
        initialized = true
    }

    /// Inflates `input` entirely.
    ///
    /// - Parameters:
    ///   - expected: if given, exactly that many bytes are returned (and producing fewer is an error).
    ///   - maxOutput: hard cap on the inflated size. Exceeding it throws, so a tiny compressed
    ///     payload from a hostile server can never expand into an unbounded allocation (zip bomb).
    ///     Defaults to `expected` when that is given.
    func inflate(_ input: [UInt8], expected: Int? = nil, maxOutput: Int? = nil) throws -> [UInt8] {
        try ensureInit()
        let limit = maxOutput ?? expected ?? Self.defaultLimit
        var output = [UInt8]()
        // Never pre-allocate from a server-supplied size: grow as real data arrives.
        output.reserveCapacity(min(limit, max(input.count * 4, 4096), Self.chunkSize * 16))
        var chunk = [UInt8](repeating: 0, count: Self.chunkSize)
        var input = input
        try input.withUnsafeMutableBufferPointer { inBuf in
            stream.pointee.next_in = inBuf.baseAddress
            stream.pointee.avail_in = uInt(clamping: inBuf.count)
            defer { stream.pointee.next_in = nil; stream.pointee.avail_in = 0 }
            repeat {
                let produced: Int = try chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.pointee.next_out = outBuf.baseAddress
                    stream.pointee.avail_out = uInt(clamping: outBuf.count)
                    let rc = CZlib.inflate(stream, Z_SYNC_FLUSH)
                    if rc != Z_OK && rc != Z_STREAM_END && rc != Z_BUF_ERROR {
                        throw RFBError.protocolViolation("inflate failed (\(rc))")
                    }
                    return outBuf.count - Int(stream.pointee.avail_out)
                }
                if produced == 0 { break }
                if let expected, output.count + produced > expected {
                    // Keep only what this rectangle needs; anything beyond is malformed.
                    output.append(contentsOf: chunk[0..<(expected - output.count)])
                    break
                }
                guard output.count + produced <= limit else {
                    throw RFBError.protocolViolation("Compressed data expands beyond \(limit) bytes")
                }
                output.append(contentsOf: chunk[0..<produced])
                if let expected, output.count == expected { break }
            } while stream.pointee.avail_in > 0 || stream.pointee.avail_out == 0
        }
        if let expected, output.count < expected {
            throw RFBError.protocolViolation("inflate produced \(output.count) of \(expected) bytes")
        }
        return output
    }

    static let chunkSize = 65_536
    /// Upper bound used when the caller gives neither `expected` nor `maxOutput`.
    static let defaultLimit = 16 << 20
}

enum Deflate {
    /// One-shot zlib compression (used by the Extended Clipboard extension).
    static func compress(_ input: [UInt8]) -> [UInt8] {
        var destLen = compressBound(uLong(input.count))
        var out = [UInt8](repeating: 0, count: Int(destLen))
        let rc = compress2(&out, &destLen, input, uLong(input.count), Z_DEFAULT_COMPRESSION)
        guard rc == Z_OK else { return [] }
        return Array(out.prefix(Int(destLen)))
    }
}
