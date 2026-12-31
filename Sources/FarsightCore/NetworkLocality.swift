// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Classifies a host as on the local network or remote, to apply "Only When Connecting Remotely" policies.
public enum NetworkLocality {
    public static func isLocal(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h.hasSuffix(".local") || !h.contains(".") && !h.contains(":") { return true }
        let octets = h.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 && h.split(separator: ".").count == 4 {
            switch (octets[0], octets[1]) {
            case (10, _), (127, _), (192, 168), (169, 254): return true
            case (172, 16...31): return true
            case (100, 64...127): return false // CGNAT / Tailscale: treat as remote
            default: return false
            }
        }
        if h.contains(":") {
            return h == "::1" || h.hasPrefix("fe80:") || h.hasPrefix("fc") || h.hasPrefix("fd")
        }
        return false
    }

    /// Hosts reached over an encrypted overlay network (Tailscale's CGNAT range and MagicDNS
    /// names), where VNC's own lack of encryption doesn't expose the session.
    public static func isEncryptedOverlay(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h.hasSuffix(".ts.net") || h.hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = h.split(separator: ".")
        let octets = parts.compactMap { Int($0) }
        return parts.count == 4 && octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }

    /// Whether a session to this host without an SSH tunnel crosses networks the user may not
    /// trust (worth warning about), as opposed to the local network or an encrypted overlay.
    public static func needsEncryptionWarning(_ host: String) -> Bool {
        !isLocal(host) && !isEncryptedOverlay(host)
    }
}
