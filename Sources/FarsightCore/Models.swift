// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import FarsightRFB

/// The operating system of a remote computer; drives defaults like key mapping and clipboard formats.
public enum RemotePlatform: String, Codable, Sendable, CaseIterable, Identifiable {
    case mac, windows, linux, raspberryPi, other
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .mac: return "Mac"
        case .windows: return "Windows"
        case .linux: return "Linux"
        case .raspberryPi: return "Raspberry Pi"
        case .other: return "Other"
        }
    }
    public var symbolName: String {
        switch self {
        case .mac: return "desktopcomputer"
        case .windows: return "pc"
        case .linux: return "display"
        case .raspberryPi: return "memorychip"
        case .other: return "rectangle.connected.to.line.below"
        }
    }
    public var defaultCommandKey: CommandKeyMapping { self == .mac ? .meta : .superKey }
    /// The authentication a new computer of this kind most likely uses.
    public var defaultAuthMethod: AuthMethod { self == .mac ? .macUser : .vncPassword }
}

public enum AuthMethod: String, Codable, Sendable, CaseIterable, Identifiable {
    /// macOS account name + password (Apple Remote Desktop / Diffie-Hellman auth).
    case macUser
    /// Classic VNC password.
    case vncPassword
    /// No authentication (trusted LAN servers only).
    case none
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .macUser: return "Mac User (account & password)"
        case .vncPassword: return "VNC Password"
        case .none: return "None"
        }
    }

    /// The only RFB security types a saved computer with this method may negotiate. Pinning
    /// stops a hostile server from downgrading a password-protected computer to no
    /// authentication, or from harvesting a macOS password through weak VNC authentication.
    public var allowedSecurityTypes: Set<SecurityType> {
        switch self {
        case .macUser: return [.appleRemoteDesktop]
        case .vncPassword: return [.vncAuthentication]
        case .none: return [.none]
        }
    }
}

/// When to trade image fidelity for responsiveness (Screens calls this Adaptive Quality / Compression).
public enum QualityMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case always
    case onlyWhenRemote
    case never
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .always: return "Always On"
        case .onlyWhenRemote: return "Only When Connecting Remotely"
        case .never: return "Never"
        }
    }
}

public enum ColorQuality: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Lossless encodings only.
    case lossless
    /// JPEG quality 8.
    case high
    /// JPEG quality 5.
    case balanced
    /// JPEG quality 2: best for slow or metered links.
    case low
    public var id: String { rawValue }
    public var jpegLevel: Int? {
        switch self {
        case .lossless: return nil
        case .high: return 8
        case .balanced: return 5
        case .low: return 2
        }
    }
}

/// iPhone / iPad pointer model.
public enum CursorMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// The cursor jumps to where you tap.
    case touch
    /// Drag anywhere to move the cursor relatively, like a laptop trackpad.
    case trackpad
    public var id: String { rawValue }
}

/// What to do on the remote computer when you disconnect.
public enum DisconnectAction: String, Codable, Sendable, CaseIterable, Identifiable {
    case nothing
    case lockScreen
    case logOut
    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .nothing: return "Do Nothing"
        case .lockScreen: return "Lock Screen"
        case .logOut: return "Log Out"
        }
    }
}

public struct SSHTunnelSettings: Codable, Sendable, Equatable, Hashable {
    public var enabled: Bool = false
    /// Defaults to the screen's host when empty.
    public var host: String = ""
    public var port: UInt16 = 22
    public var username: String = ""
    /// Authenticate with a password stored in the Keychain (instead of a key / ssh-agent).
    public var usePassword: Bool = false
    /// Name of a key stored in the key manager, or nil for ssh-agent / default identity.
    public var keyName: String?
    /// Remote directory (relative to the SSH user's home) that dropped files are copied to.
    public var uploadDirectory: String = "Desktop"
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SSHTunnelSettings()
        func v<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? fallback }
        // `enabled` is security-relevant: a damaged value must never silently turn the tunnel
        // off and send the session in the clear. Fail closed (tunnel on) and keep the computer:
        // dropping it would delete it from disk, and from every synced device, on the next save.
        if c.contains(.enabled) {
            enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        } else {
            enabled = d.enabled
        }
        host = v(.host, d.host)
        port = v(.port, d.port)
        username = v(.username, d.username)
        usePassword = v(.usePassword, d.usePassword)
        keyName = v(.keyName, nil as String?)
        uploadDirectory = v(.uploadDirectory, d.uploadDirectory)
    }
}

/// A saved connection ("Custom Screen").
public struct SavedScreen: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID = UUID()
    public var name: String
    public var host: String
    public var port: UInt16 = 5900
    /// Bonjour service name, for computers saved from Nearby: resolved at connect time, so the
    /// connection follows the computer across address changes.
    public var bonjourName: String?
    public var platform: RemotePlatform = .mac
    public var authMethod: AuthMethod = .macUser
    public var username: String = ""
    public var groupID: UUID?
    public var tags: [String] = []
    public var isFavorite: Bool = false
    public var ssh = SSHTunnelSettings()

    // Controls
    public var viewOnly = false
    public var sharedClipboard = true
    public var cursorMode: CursorMode = .touch
    public var rememberDisplay = true
    /// 0 = all displays, 1...n = a single display.
    public var lastDisplay = 0
    public var commandKey: CommandKeyMapping?
    public var resizeRemoteToFit = false

    // Quality
    public var qualityMode: QualityMode = .onlyWhenRemote
    public var colorQuality: ColorQuality = .high

    // Security
    public var disconnectAction: DisconnectAction = .nothing
    /// MAC address for Wake-on-LAN, e.g. "a4:83:e7:12:34:56".
    public var wakeOnLANAddress: String = ""

    public var createdAt = Date()
    /// Last edit, used to merge concurrent changes from other devices.
    public var modifiedAt = Date()
    public var lastConnectedAt: Date?

    public init(name: String, host: String, port: UInt16 = 5900) {
        self.name = name
        self.host = host
        self.port = port
    }

    /// Tolerant decoding: missing fields, and values this version doesn't understand (e.g. an
    /// enum case added by a newer version on another device), fall back to their defaults
    /// instead of failing the whole library.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SavedScreen(name: "", host: "")
        func v<T: Decodable>(_ k: CodingKeys, _ fallback: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? fallback }
        // A computer needs a name and somewhere to connect; anything else falls back to defaults.
        name = try c.decode(String.self, forKey: .name)
        host = v(.host, d.host)
        port = v(.port, d.port)
        bonjourName = v(.bonjourName, nil as String?)
        // Hand-written entries may lack an id. Derive a stable one from the address rather than
        // minting a fresh UUID per decode, which would duplicate the entry on every merge.
        id = v(.id, nil as UUID?) ?? Self.derivedID(name: name, host: host, port: port, bonjourName: bonjourName)
        if host.isEmpty && bonjourName == nil {
            throw DecodingError.dataCorruptedError(forKey: .host, in: c, debugDescription: "Computer has no address")
        }
        platform = v(.platform, d.platform)
        authMethod = v(.authMethod, d.authMethod)
        username = v(.username, d.username)
        groupID = v(.groupID, nil as UUID?)
        tags = v(.tags, d.tags)
        isFavorite = v(.isFavorite, d.isFavorite)
        // Falling back to defaults here would turn a computer's SSH tunnel off, so a damaged
        // block fails closed: tunnel on (connect-time validation then blocks a clear-text fallback).
        if c.contains(.ssh) {
            if let decoded = try? c.decode(SSHTunnelSettings.self, forKey: .ssh) { ssh = decoded }
            else { var closed = d.ssh; closed.enabled = true; ssh = closed }
        } else {
            ssh = d.ssh
        }
        viewOnly = v(.viewOnly, d.viewOnly)
        sharedClipboard = v(.sharedClipboard, d.sharedClipboard)
        cursorMode = v(.cursorMode, d.cursorMode)
        rememberDisplay = v(.rememberDisplay, d.rememberDisplay)
        lastDisplay = v(.lastDisplay, d.lastDisplay)
        commandKey = v(.commandKey, nil as CommandKeyMapping?)
        resizeRemoteToFit = v(.resizeRemoteToFit, d.resizeRemoteToFit)
        qualityMode = v(.qualityMode, d.qualityMode)
        colorQuality = v(.colorQuality, d.colorQuality)
        disconnectAction = v(.disconnectAction, d.disconnectAction)
        wakeOnLANAddress = v(.wakeOnLANAddress, d.wakeOnLANAddress)
        createdAt = v(.createdAt, d.createdAt)
        modifiedAt = v(.modifiedAt, createdAt)
        lastConnectedAt = v(.lastConnectedAt, nil as Date?)
    }

    /// Where this computer's VNC/account password may be sent. Stored with the Keychain item;
    /// if the library file is changed to send it elsewhere, the saved password isn't used.
    public var passwordBinding: String {
        let tunnel = ssh.enabled ? "ssh:\(ssh.host.lowercased()):\(ssh.port):\(ssh.username)" : "direct"
        return Self.digest("vnc\u{0}\(host.lowercased())\u{0}\(port)\u{0}\(bonjourName ?? "")\u{0}\(authMethod.rawValue)\u{0}\(tunnel)")
    }

    /// Where this computer's SSH password may be sent.
    public var sshPasswordBinding: String {
        let sshHost = ssh.host.isEmpty ? host : ssh.host
        return Self.digest("ssh\u{0}\(sshHost.lowercased())\u{0}\(ssh.port)\u{0}\(ssh.username)")
    }

    /// A short, stable hex digest (two FNV-1a passes; not a secret, just an identity check).
    static func digest(_ text: String) -> String {
        let bytes = Array(text.utf8)
        func fnv(_ seed: UInt64) -> UInt64 {
            var h = seed
            for b in bytes { h ^= UInt64(b); h = h &* 0x100000001b3 }
            return h
        }
        return String(format: "%016llx%016llx", fnv(0xcbf29ce484222325), fnv(0x84222325cbf29ce4))
    }

    static func derivedID(name: String, host: String, port: UInt16, bonjourName: String?) -> UUID {
        // Two FNV-1a passes with different offsets give 128 stable bits (not cryptographic).
        let key = Array("\(name)\u{0}\(host)\u{0}\(port)\u{0}\(bonjourName ?? "")".utf8)
        func fnv(_ seed: UInt64) -> UInt64 {
            key.reduce(seed) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
        }
        let a = fnv(0xCBF2_9CE4_8422_2325), b = fnv(0x8422_2325_CBF2_9CE4)
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: a >> (8 * i)); bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (8 * i)) }
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5-style marker
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    public var effectiveCommandKey: CommandKeyMapping { commandKey ?? platform.defaultCommandKey }
    public var address: String {
        if let bonjourName, host.isEmpty { return bonjourName }
        return port == 5900 ? host : "\(host):\(port)"
    }
}

public struct ScreenGroup: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID = UUID()
    public var name: String
    public var symbolName: String = "folder"
    /// Last edit, so merges keep the newest rename and an undone deletion beats its tombstone.
    public var modifiedAt = Date()
    public init(name: String, symbolName: String = "folder") {
        self.name = name
        self.symbolName = symbolName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = ((try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? nil) ?? UUID()
        name = ((try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil) ?? "Group"
        symbolName = ((try? c.decodeIfPresent(String.self, forKey: .symbolName)) ?? nil) ?? "folder"
        modifiedAt = ((try? c.decodeIfPresent(Date.self, forKey: .modifiedAt)) ?? nil) ?? .distantPast
    }
}

/// A temporary connection (Quick Connect, URL) kept in Recents.
public struct RecentConnection: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID = UUID()
    public var host: String
    public var port: UInt16
    public var username: String?
    public var connectedAt: Date
    /// When true, `host`/`port`/`username` are the SSH side and `vncPort` the VNC server behind it.
    public var viaSSH: Bool = false
    public var vncPort: UInt16?

    public init(host: String, port: UInt16, username: String?, connectedAt: Date, viaSSH: Bool = false, vncPort: UInt16? = nil) {
        self.host = host; self.port = port; self.username = username
        self.connectedAt = connectedAt; self.viaSSH = viaSSH; self.vncPort = vncPort
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = ((try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? nil) ?? UUID()
        host = try c.decode(String.self, forKey: .host)
        port = ((try? c.decodeIfPresent(UInt16.self, forKey: .port)) ?? nil) ?? 5900
        username = (try? c.decodeIfPresent(String.self, forKey: .username)) ?? nil
        connectedAt = ((try? c.decodeIfPresent(Date.self, forKey: .connectedAt)) ?? nil) ?? Date()
        viaSSH = ((try? c.decodeIfPresent(Bool.self, forKey: .viaSSH)) ?? nil) ?? false
        vncPort = (try? c.decodeIfPresent(UInt16.self, forKey: .vncPort)) ?? nil
    }
}
