// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(Darwin)
import Darwin
#endif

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
        // 100.64.0.0/10 is also carrier-grade NAT space used by ISPs, so it only counts as
        // Tailscale when this device has a Tailscale interface address in that range.
        guard isCGNAT(h) else { return false }
        return hasOverlayInterface()
    }

    static func isCGNAT(_ h: String) -> Bool {
        let parts = h.split(separator: ".")
        let octets = parts.compactMap { Int($0) }
        return parts.count == 4 && octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }

    /// Whether a tunnel interface (utun*, as Tailscale uses) holds a 100.64.0.0/10 address.
    static func hasOverlayInterface() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(head) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = p {
            defer { p = ifa.pointee.ifa_next }
            guard let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.pointee.ifa_name).hasPrefix("utun") else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if ip >> 22 == (100 << 2 | 1) { return true }   // 100.64.0.0/10
        }
        return false
    }

    /// Whether a session to this host without an SSH tunnel crosses networks the user may not
    /// trust (worth warning about), as opposed to the local network or an encrypted overlay.
    public static func needsEncryptionWarning(_ host: String) -> Bool {
        !isLocal(host) && !isEncryptedOverlay(host)
    }
}
