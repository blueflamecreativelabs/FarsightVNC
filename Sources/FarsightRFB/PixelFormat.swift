// SPDX-License-Identifier: GPL-3.0-or-later

/// RFB PIXEL_FORMAT (RFC 6143 §7.4).
public struct PixelFormat: Equatable, Sendable {
    public var bitsPerPixel: UInt8
    public var depth: UInt8
    public var bigEndian: Bool
    public var trueColor: Bool
    public var redMax: UInt16
    public var greenMax: UInt16
    public var blueMax: UInt16
    public var redShift: UInt8
    public var greenShift: UInt8
    public var blueShift: UInt8

    /// 32bpp, depth 24, little-endian `0x00RRGGBB`. Memory layout B,G,R,X maps directly
    /// onto a CoreGraphics `byteOrder32Little | noneSkipFirst` bitmap, so no conversion is needed.
    public static let bgrx32 = PixelFormat(bitsPerPixel: 32, depth: 24, bigEndian: false, trueColor: true,
                                           redMax: 255, greenMax: 255, blueMax: 255,
                                           redShift: 16, greenShift: 8, blueShift: 0)

    /// Tight and ZRLE use compact 3-byte pixels for this format.
    var usesCompactPixels: Bool {
        bitsPerPixel == 32 && depth <= 24 && trueColor && redMax == 255 && greenMax == 255 && blueMax == 255
    }

    func encode(into w: inout ByteWriter) {
        w.u8(bitsPerPixel); w.u8(depth); w.u8(bigEndian ? 1 : 0); w.u8(trueColor ? 1 : 0)
        w.u16(redMax); w.u16(greenMax); w.u16(blueMax)
        w.u8(redShift); w.u8(greenShift); w.u8(blueShift)
        w.padding(3)
    }

    static func decode(_ b: [UInt8]) -> PixelFormat {
        PixelFormat(bitsPerPixel: b[0], depth: b[1], bigEndian: b[2] != 0, trueColor: b[3] != 0,
                    redMax: UInt16(b[4]) << 8 | UInt16(b[5]),
                    greenMax: UInt16(b[6]) << 8 | UInt16(b[7]),
                    blueMax: UInt16(b[8]) << 8 | UInt16(b[9]),
                    redShift: b[10], greenShift: b[11], blueShift: b[12])
    }
}
