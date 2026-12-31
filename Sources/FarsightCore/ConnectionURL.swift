// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Parses the URL schemes Farsight handles:
///
/// - `farsight://<saved name | host>` opens a saved screen (or connects if none matches)
/// - `vnc://[user[:password]@]host[:port]` connects to an unsaved computer
/// - `ssh://[user[:password]@]host[:sshPort]` connects through an SSH tunnel
///
/// Query options (case-sensitive): `ssh-key=<name>`, `guest=true`, `observe=true`, `vnc-port=<port>`.
public struct ConnectionURL: Equatable, Sendable {
    public enum Kind: Sendable, Equatable { case saved, vnc, ssh }

    public var kind: Kind
    public var host: String
    public var port: UInt16?
    public var username: String?
    public var password: String?
    public var sshKeyName: String?
    public var guest = false
    public var observe = false
    /// For ssh:// URLs: the VNC port on the far side of the tunnel.
    public var vncPort: UInt16 = 5900

    public static let schemes: Set<String> = ["farsight", "vnc", "ssh"]

    public init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), Self.schemes.contains(scheme),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        switch scheme {
        case "vnc": kind = .vnc
        case "ssh": kind = .ssh
        default: kind = .saved
        }
        guard let host = comps.host ?? (comps.path.isEmpty ? nil : comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))),
              !host.isEmpty else { return nil }
        let decodedHost = host.removingPercentEncoding ?? host
        let user = comps.user?.removingPercentEncoding
        // Links are untrusted input that can end up on an ssh command line: reject anything
        // that isn't a plain host name / address or user name (e.g. "-oProxyCommand=…").
        if kind != .saved || decodedHost.contains(".") || decodedHost.contains(":") {
            guard SSHValidation.isValidHost(decodedHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
            else { return nil }
        }
        guard decodedHost.first != "-", !decodedHost.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        if let user, !SSHValidation.isValidUsername(user) { return nil }
        self.host = decodedHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        port = comps.port.flatMap { UInt16(exactly: $0) }
        username = user
        password = comps.password?.removingPercentEncoding
        for item in comps.queryItems ?? [] {
            switch item.name {
            case "ssh-key": sshKeyName = item.value
            case "guest": guest = item.value == "true"
            case "observe": observe = item.value == "true"
            case "vnc-port": if let v = item.value.flatMap(UInt16.init) { vncPort = v }
            default: break
            }
        }
    }

    public init?(string: String) {
        guard let url = URL(string: string) else { return nil }
        self.init(url)
    }

    /// Parses user input from Quick Connect: bare hosts, host:port, or any supported URL.
    public static func parseQuickConnect(_ input: String) -> ConnectionURL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") { return ConnectionURL(string: trimmed) }
        // IPv6 literal without brackets
        if trimmed.filter({ $0 == ":" }).count > 1, !trimmed.hasPrefix("[") {
            return ConnectionURL(string: "vnc://[\(trimmed)]")
        }
        return ConnectionURL(string: "vnc://\(trimmed)")
    }

    /// Builds a shareable URL for a saved screen (never embeds the password).
    public static func url(for screen: SavedScreen, observe: Bool = false) -> URL? {
        var c = URLComponents()
        if screen.ssh.enabled {
            c.scheme = "ssh"
            c.host = screen.ssh.host.isEmpty ? screen.host : screen.ssh.host
            if screen.ssh.port != 22 { c.port = Int(screen.ssh.port) }
            if !screen.ssh.username.isEmpty { c.user = screen.ssh.username }
            var items = [URLQueryItem]()
            if let key = screen.ssh.keyName { items.append(.init(name: "ssh-key", value: key)) }
            if screen.port != 5900 { items.append(.init(name: "vnc-port", value: String(screen.port))) }
            if observe { items.append(.init(name: "observe", value: "true")) }
            c.queryItems = items.isEmpty ? nil : items
        } else {
            c.scheme = "vnc"
            c.host = screen.host
            if screen.port != 5900 { c.port = Int(screen.port) }
            if !screen.username.isEmpty { c.user = screen.username }
            if observe { c.queryItems = [.init(name: "observe", value: "true")] }
        }
        return c.url
    }
}
