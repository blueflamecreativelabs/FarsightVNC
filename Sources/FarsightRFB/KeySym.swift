// SPDX-License-Identifier: GPL-3.0-or-later

/// X11 keysyms used by RFB KeyEvent messages.
public enum KeySym {
    public static let backSpace: UInt32 = 0xFF08
    public static let tab: UInt32 = 0xFF09
    public static let returnKey: UInt32 = 0xFF0D
    public static let escape: UInt32 = 0xFF1B
    public static let delete: UInt32 = 0xFFFF
    public static let home: UInt32 = 0xFF50
    public static let left: UInt32 = 0xFF51
    public static let up: UInt32 = 0xFF52
    public static let right: UInt32 = 0xFF53
    public static let down: UInt32 = 0xFF54
    public static let pageUp: UInt32 = 0xFF55
    public static let pageDown: UInt32 = 0xFF56
    public static let end: UInt32 = 0xFF57
    public static let insert: UInt32 = 0xFF63
    public static let keypadEnter: UInt32 = 0xFF8D
    public static let shiftL: UInt32 = 0xFFE1
    public static let shiftR: UInt32 = 0xFFE2
    public static let controlL: UInt32 = 0xFFE3
    public static let controlR: UInt32 = 0xFFE4
    public static let capsLock: UInt32 = 0xFFE5
    public static let metaL: UInt32 = 0xFFE7
    public static let metaR: UInt32 = 0xFFE8
    public static let altL: UInt32 = 0xFFE9
    public static let altR: UInt32 = 0xFFEA
    public static let superL: UInt32 = 0xFFEB
    public static let superR: UInt32 = 0xFFEC
    public static let space: UInt32 = 0x0020

    /// F1 ... F24.
    public static func function(_ n: Int) -> UInt32 { 0xFFBE + UInt32(max(1, min(n, 24)) - 1) }

    /// Maps a Unicode scalar to a keysym (Latin-1 directly, everything else via the 0x01000000 range).
    public static func forScalar(_ scalar: Unicode.Scalar) -> UInt32 {
        switch scalar.value {
        case 0x08: return backSpace
        case 0x09: return tab
        case 0x0A, 0x0D: return returnKey
        case 0x1B: return escape
        case 0x7F: return delete
        case 0x20...0x7E, 0xA0...0xFF: return scalar.value
        default: return 0x0100_0000 | scalar.value
        }
    }
}

/// How the local Command / Windows key is presented to the server.
public enum CommandKeyMapping: String, Codable, Sendable, CaseIterable {
    /// macOS Screen Sharing treats Meta as Command.
    case meta
    /// Linux and Windows servers expect Super for the "Windows" key.
    case superKey

    public var leftKeysym: UInt32 { self == .meta ? KeySym.metaL : KeySym.superL }
    public var rightKeysym: UInt32 { self == .meta ? KeySym.metaR : KeySym.superR }
}
