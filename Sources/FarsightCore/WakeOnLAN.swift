// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Sends a Wake-on-LAN magic packet so a sleeping computer becomes reachable.
public enum WakeOnLAN {
    public enum WakeError: Error, LocalizedError {
        case invalidMACAddress
        case socket(String)
        public var errorDescription: String? {
            switch self {
            case .invalidMACAddress: return "Invalid MAC address"
            case .socket(let m): return "Could not send wake packet: \(m)"
            }
        }
    }

    public static func parseMAC(_ string: String) -> [UInt8]? {
        let hex = string.lowercased().filter { $0.isHexDigit }
        guard hex.count == 12 else { return nil }
        var out = [UInt8]()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        return out
    }

    /// 6 × 0xFF followed by the MAC address repeated 16 times.
    public static func magicPacket(mac: [UInt8]) -> [UInt8] {
        [UInt8](repeating: 0xFF, count: 6) + (0..<16).flatMap { _ in mac }
    }

    public static func wake(mac string: String, broadcast: String = "255.255.255.255", port: UInt16 = 9) throws {
        guard let mac = parseMAC(string) else { throw WakeError.invalidMACAddress }
        let packet = magicPacket(mac: mac)
        let fd = socket(AF_INET, SOCK_DGRAM, Int32(IPPROTO_UDP))
        guard fd >= 0 else { throw WakeError.socket("socket() failed") }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(broadcast)
        let sent = packet.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else { throw WakeError.socket(String(cString: strerror(errno))) }
    }
}
