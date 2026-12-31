// SPDX-License-Identifier: GPL-3.0-or-later

public struct RFBRect: Equatable, Hashable, Sendable {
    public var x: Int, y: Int, width: Int, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public func intersection(_ o: RFBRect) -> RFBRect {
        let nx = max(x, o.x), ny = max(y, o.y)
        let r = RFBRect(x: nx, y: ny, width: min(maxX, o.maxX) - nx, height: min(maxY, o.maxY) - ny)
        return r.isEmpty ? RFBRect(x: 0, y: 0, width: 0, height: 0) : r
    }

    public func union(_ o: RFBRect) -> RFBRect {
        if isEmpty { return o }
        if o.isEmpty { return self }
        let nx = min(x, o.x), ny = min(y, o.y)
        return RFBRect(x: nx, y: ny, width: max(maxX, o.maxX) - nx, height: max(maxY, o.maxY) - ny)
    }
}

/// The client-side copy of the remote desktop as 32-bit `0xFFRRGGBB` pixels.
///
/// A value type: snapshots handed to the UI are copy-on-write and never observe later updates.
public struct Framebuffer: Sendable, Equatable {
    public private(set) var width: Int
    public private(set) var height: Int
    public internal(set) var pixels: [UInt32]

    public init(width: Int, height: Int, fill: UInt32 = 0xFF00_0000) {
        self.width = max(0, width)
        self.height = max(0, height)
        pixels = [UInt32](repeating: fill, count: self.width * self.height)
    }

    public var bounds: RFBRect { RFBRect(x: 0, y: 0, width: width, height: height) }

    public subscript(x: Int, y: Int) -> UInt32 {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    public mutating func resize(width: Int, height: Int) {
        let old = self
        self = Framebuffer(width: width, height: height)
        let w = min(old.width, self.width), h = min(old.height, self.height)
        guard w > 0, h > 0 else { return }
        let newWidth = self.width
        pixels.withUnsafeMutableBufferPointer { dst in
            old.pixels.withUnsafeBufferPointer { src in
                for row in 0..<h {
                    (dst.baseAddress! + row * newWidth).update(from: src.baseAddress! + row * old.width, count: w)
                }
            }
        }
    }

    public mutating func fill(_ rect: RFBRect, color: UInt32) {
        let r = rect.intersection(bounds)
        guard !r.isEmpty else { return }
        pixels.withUnsafeMutableBufferPointer { p in
            for row in r.y..<r.maxY {
                let base = row * width
                for col in r.x..<r.maxX { p[base + col] = color }
            }
        }
    }

    /// Writes a `rect.width * rect.height` block of pixels. Out-of-bounds parts are clipped.
    public mutating func blit(_ rect: RFBRect, pixels src: [UInt32]) {
        let r = rect.intersection(bounds)
        guard !r.isEmpty, src.count >= rect.width * rect.height else { return }
        let w = width
        pixels.withUnsafeMutableBufferPointer { dst in
            src.withUnsafeBufferPointer { s in
                for row in r.y..<r.maxY {
                    let srcBase = (row - rect.y) * rect.width + (r.x - rect.x)
                    let dstBase = row * w + r.x
                    (dst.baseAddress! + dstBase).update(from: s.baseAddress! + srcBase, count: r.width)
                }
            }
        }
    }

    /// CopyRect: copies the region at (srcX, srcY) to `dest`, handling overlap.
    public mutating func copy(from srcX: Int, _ srcY: Int, to dest: RFBRect) {
        let src = RFBRect(x: srcX, y: srcY, width: dest.width, height: dest.height)
        guard src.intersection(bounds) == src, dest.intersection(bounds) == dest else { return }
        let w = width
        pixels.withUnsafeMutableBufferPointer { p in
            let rows: [Int] = dest.y > srcY ? Array((0..<dest.height).reversed()) : Array(0..<dest.height)
            for r in rows {
                let s = (srcY + r) * w + srcX
                let d = (dest.y + r) * w + dest.x
                if d > s {
                    for i in (0..<dest.width).reversed() { p[d + i] = p[s + i] }
                } else {
                    for i in 0..<dest.width { p[d + i] = p[s + i] }
                }
            }
        }
    }

    /// Extracts a sub-region (e.g. a single monitor of a multi-display desktop).
    public func cropped(to rect: RFBRect) -> Framebuffer {
        let r = rect.intersection(bounds)
        var out = Framebuffer(width: r.width, height: r.height)
        guard !r.isEmpty else { return out }
        let w = width
        out.pixels.withUnsafeMutableBufferPointer { dst in
            pixels.withUnsafeBufferPointer { src in
                for row in 0..<r.height {
                    (dst.baseAddress! + row * r.width).update(from: src.baseAddress! + (r.y + row) * w + r.x, count: r.width)
                }
            }
        }
        return out
    }
}

/// A remote cursor shape from the Cursor pseudo-encoding.
public struct RemoteCursor: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var hotspotX: Int
    public var hotspotY: Int
    /// Premultiplied-friendly `0xAARRGGBB`; transparent pixels are 0.
    public var pixels: [UInt32]
}

/// A physical monitor reported by the ExtendedDesktopSize pseudo-encoding.
public struct RemoteScreen: Sendable, Equatable, Hashable, Identifiable {
    public var id: UInt32
    public var frame: RFBRect
    public var flags: UInt32
}
