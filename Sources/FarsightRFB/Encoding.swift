// SPDX-License-Identifier: GPL-3.0-or-later

/// RFB encoding and pseudo-encoding identifiers.
public struct RFBEncoding: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: Int32
    public init(rawValue: Int32) { self.rawValue = rawValue }

    public static let raw = RFBEncoding(rawValue: 0)
    public static let copyRect = RFBEncoding(rawValue: 1)
    public static let rre = RFBEncoding(rawValue: 2)
    public static let hextile = RFBEncoding(rawValue: 5)
    public static let zlib = RFBEncoding(rawValue: 6)
    public static let tight = RFBEncoding(rawValue: 7)
    public static let zrle = RFBEncoding(rawValue: 16)

    // Pseudo-encodings
    public static let cursor = RFBEncoding(rawValue: -239)
    public static let desktopSize = RFBEncoding(rawValue: -223)
    public static let lastRect = RFBEncoding(rawValue: -224)
    public static let extendedDesktopSize = RFBEncoding(rawValue: -308)
    public static let desktopName = RFBEncoding(rawValue: -307)
    public static let extendedClipboard = RFBEncoding(rawValue: Int32(bitPattern: 0xC0A1_E5CE))

    /// Tight JPEG quality level 0 (worst) – 9 (best).
    public static func jpegQuality(_ level: Int) -> RFBEncoding {
        RFBEncoding(rawValue: -32 + Int32(min(max(level, 0), 9)))
    }

    /// zlib compression level 0 (fastest) – 9 (smallest).
    public static func compressionLevel(_ level: Int) -> RFBEncoding {
        RFBEncoding(rawValue: -256 + Int32(min(max(level, 0), 9)))
    }

    public var description: String {
        switch self {
        case .raw: return "Raw"
        case .copyRect: return "CopyRect"
        case .rre: return "RRE"
        case .hextile: return "Hextile"
        case .zlib: return "Zlib"
        case .tight: return "Tight"
        case .zrle: return "ZRLE"
        case .cursor: return "Cursor"
        case .desktopSize: return "DesktopSize"
        case .lastRect: return "LastRect"
        case .extendedDesktopSize: return "ExtendedDesktopSize"
        case .desktopName: return "DesktopName"
        case .extendedClipboard: return "ExtendedClipboard"
        default: return "Encoding(\(rawValue))"
        }
    }

    /// The default preference order: the most efficient encodings first.
    public static let defaultPreference: [RFBEncoding] = [.copyRect, .tight, .zrle, .hextile, .zlib, .rre, .raw]
}
