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

    /// Inflates `input` entirely. If `expected` is given, exactly that many bytes are returned.
    func inflate(_ input: [UInt8], expected: Int? = nil) throws -> [UInt8] {
        try ensureInit()
        var output = [UInt8]()
        output.reserveCapacity(expected ?? input.count * 4)
        var chunk = [UInt8](repeating: 0, count: max(expected ?? 0, 65_536))
        var input = input
        try input.withUnsafeMutableBufferPointer { inBuf in
            stream.pointee.next_in = inBuf.baseAddress
            stream.pointee.avail_in = uInt(inBuf.count)
            repeat {
                let produced: Int = try chunk.withUnsafeMutableBufferPointer { outBuf in
                    stream.pointee.next_out = outBuf.baseAddress
                    stream.pointee.avail_out = uInt(outBuf.count)
                    let rc = CZlib.inflate(stream, Z_SYNC_FLUSH)
                    if rc != Z_OK && rc != Z_STREAM_END && rc != Z_BUF_ERROR {
                        throw RFBError.protocolViolation("inflate failed (\(rc))")
                    }
                    return outBuf.count - Int(stream.pointee.avail_out)
                }
                output.append(contentsOf: chunk[0..<produced])
                if produced == 0 { break }
                if let expected, output.count >= expected { break }
            } while stream.pointee.avail_in > 0 || stream.pointee.avail_out == 0
            stream.pointee.next_in = nil
        }
        if let expected {
            guard output.count >= expected else {
                throw RFBError.protocolViolation("inflate produced \(output.count) of \(expected) bytes")
            }
            if output.count > expected { output.removeLast(output.count - expected) }
        }
        return output
    }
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
