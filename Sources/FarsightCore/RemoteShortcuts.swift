// SPDX-License-Identifier: GPL-3.0-or-later
import FarsightRFB

/// A key chord sent to the remote computer.
public struct RemoteShortcut: Sendable, Equatable, Identifiable, Codable {
    public var id: String
    public var title: String
    public var keysym: UInt32
    /// Modifier keysyms, held while `keysym` is tapped. Use `RemoteShortcut.command` for ⌘/⊞.
    public var modifiers: [UInt32]

    public init(id: String, title: String, keysym: UInt32, modifiers: [UInt32] = []) {
        self.id = id; self.title = title; self.keysym = keysym; self.modifiers = modifiers
    }

    /// Placeholder resolved to Meta or Super according to the screen's command-key mapping.
    public static let command: UInt32 = 0xFFFF_FFFF

    public func resolvedModifiers(_ mapping: CommandKeyMapping) -> [UInt32] {
        modifiers.map { $0 == Self.command ? mapping.leftKeysym : $0 }
    }

    public static let missionControl = RemoteShortcut(id: "mission-control", title: "Mission Control", keysym: KeySym.up, modifiers: [KeySym.controlL])
    public static let appWindows = RemoteShortcut(id: "app-windows", title: "App Windows", keysym: KeySym.down, modifiers: [KeySym.controlL])
    public static let previousSpace = RemoteShortcut(id: "space-left", title: "Previous Space", keysym: KeySym.left, modifiers: [KeySym.controlL])
    public static let nextSpace = RemoteShortcut(id: "space-right", title: "Next Space", keysym: KeySym.right, modifiers: [KeySym.controlL])
    public static let appSwitcher = RemoteShortcut(id: "app-switcher", title: "Switch Apps", keysym: KeySym.tab, modifiers: [command])
    public static let spotlight = RemoteShortcut(id: "spotlight", title: "Spotlight", keysym: KeySym.space, modifiers: [command])
    public static let screenshot = RemoteShortcut(id: "screenshot", title: "Screenshot", keysym: 0x34, modifiers: [command, KeySym.shiftL])
    public static let lockScreen = RemoteShortcut(id: "lock", title: "Lock Screen", keysym: 0x71, modifiers: [KeySym.controlL, command])
    public static let logOut = RemoteShortcut(id: "logout", title: "Log Out", keysym: 0x71, modifiers: [command, KeySym.shiftL])
    public static let controlAltDelete = RemoteShortcut(id: "cad", title: "Ctrl-Alt-Delete", keysym: KeySym.delete, modifiers: [KeySym.controlL, KeySym.altL])
    public static let escape = RemoteShortcut(id: "esc", title: "Escape", keysym: KeySym.escape)

    public static func defaults(for platform: RemotePlatform) -> [RemoteShortcut] {
        switch platform {
        case .mac: return [.escape, .appSwitcher, .spotlight, .missionControl, .appWindows, .previousSpace, .nextSpace, .screenshot, .lockScreen]
        default: return [.escape, .controlAltDelete, RemoteShortcut(id: "start", title: "Start Menu", keysym: KeySym.superL),
                         RemoteShortcut(id: "alt-tab", title: "Switch Apps", keysym: KeySym.tab, modifiers: [KeySym.altL])]
        }
    }

    /// The key sequence for an on-disconnect action, or nil.
    public static func forDisconnectAction(_ action: DisconnectAction, platform: RemotePlatform) -> RemoteShortcut? {
        switch (action, platform) {
        case (.nothing, _): return nil
        case (.lockScreen, .mac): return .lockScreen
        case (.lockScreen, _): return RemoteShortcut(id: "win-lock", title: "Lock", keysym: 0x6C, modifiers: [KeySym.superL])
        case (.logOut, .mac): return .logOut
        case (.logOut, _): return nil
        }
    }
}
