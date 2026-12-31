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
        case .linux: return "terminal"
        case .raspberryPi: return "cpu"
        case .other: return "display"
        }
    }
    public var defaultCommandKey: CommandKeyMapping { self == .mac ? .meta : .superKey }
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
    /// Name of a key stored in the key manager, or nil for ssh-agent / default identity.
    public var keyName: String?
    /// Remote directory (relative to the SSH user's home) that dropped files are copied to.
    public var uploadDirectory: String = "Desktop"
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SSHTunnelSettings()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? d.host
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? d.port
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? d.username
        keyName = try c.decodeIfPresent(String.self, forKey: .keyName)
        uploadDirectory = try c.decodeIfPresent(String.self, forKey: .uploadDirectory) ?? d.uploadDirectory
    }
}

/// A saved connection ("Custom Screen").
public struct SavedScreen: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID = UUID()
    public var name: String
    public var host: String
    public var port: UInt16 = 5900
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
    public var lastConnectedAt: Date?

    public init(name: String, host: String, port: UInt16 = 5900) {
        self.name = name
        self.host = host
        self.port = port
    }

    /// Tolerant decoding: fields added in later versions fall back to their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SavedScreen(name: "", host: "")
        func v<T: Decodable>(_ k: CodingKeys, _ fallback: T) throws -> T { try c.decodeIfPresent(T.self, forKey: k) ?? fallback }
        id = try v(.id, UUID())
        name = try v(.name, d.name)
        host = try v(.host, d.host)
        port = try v(.port, d.port)
        platform = try v(.platform, d.platform)
        authMethod = try v(.authMethod, d.authMethod)
        username = try v(.username, d.username)
        groupID = try c.decodeIfPresent(UUID.self, forKey: .groupID)
        tags = try v(.tags, d.tags)
        isFavorite = try v(.isFavorite, d.isFavorite)
        ssh = try v(.ssh, d.ssh)
        viewOnly = try v(.viewOnly, d.viewOnly)
        sharedClipboard = try v(.sharedClipboard, d.sharedClipboard)
        cursorMode = try v(.cursorMode, d.cursorMode)
        rememberDisplay = try v(.rememberDisplay, d.rememberDisplay)
        lastDisplay = try v(.lastDisplay, d.lastDisplay)
        commandKey = try c.decodeIfPresent(CommandKeyMapping.self, forKey: .commandKey)
        resizeRemoteToFit = try v(.resizeRemoteToFit, d.resizeRemoteToFit)
        qualityMode = try v(.qualityMode, d.qualityMode)
        colorQuality = try v(.colorQuality, d.colorQuality)
        disconnectAction = try v(.disconnectAction, d.disconnectAction)
        wakeOnLANAddress = try v(.wakeOnLANAddress, d.wakeOnLANAddress)
        createdAt = try v(.createdAt, d.createdAt)
        lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }

    public var effectiveCommandKey: CommandKeyMapping { commandKey ?? platform.defaultCommandKey }
    public var address: String { port == 5900 ? host : "\(host):\(port)" }
}

public struct ScreenGroup: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID = UUID()
    public var name: String
    public var symbolName: String = "folder"
    public init(name: String, symbolName: String = "folder") {
        self.name = name
        self.symbolName = symbolName
    }
}

/// A temporary connection (Quick Connect, URL) kept in Recents.
public struct RecentConnection: Codable, Sendable, Identifiable, Equatable, Hashable {
    public var id: UUID = UUID()
    public var host: String
    public var port: UInt16
    public var username: String?
    public var connectedAt: Date
    public var viaSSH: Bool = false
}
