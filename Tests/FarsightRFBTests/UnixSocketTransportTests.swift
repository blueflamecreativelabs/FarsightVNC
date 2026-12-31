// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import FarsightRFB

/// The SSH tunnel forwards VNC over a private Unix-domain socket instead of a loopback TCP
/// port; make sure Network.framework really speaks to one.
@Suite struct UnixSocketTransportTests {
    @Test func roundTripsOverUnixSocket() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fs-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("s").path

        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(server >= 0)
        defer { Darwin.close(server) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            _ = path.utf8CString.withUnsafeBytes { src in memcpy(buf.baseAddress!, src.baseAddress!, min(buf.count - 1, src.count)) }
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        #expect(bound == 0)
        #expect(listen(server, 1) == 0)

        // Echo server on a background thread: greets, then echoes one message.
        let echo = Thread {
            let c = accept(server, nil, nil)
            guard c >= 0 else { return }
            _ = "RFB 003.008\n".withCString { write(c, $0, 12) }
            var buf = [UInt8](repeating: 0, count: 64)
            let n = read(c, &buf, buf.count)
            if n > 0 { _ = write(c, buf, n) }
            Darwin.close(c)
        }
        echo.start()

        let t = NetworkTransport(unixSocketPath: path)
        try await t.open(timeout: 5)
        var greeting = Data()
        while greeting.count < 12 { greeting += try await t.receive(maxLength: 12 - greeting.count) }
        #expect(String(decoding: greeting, as: UTF8.self) == "RFB 003.008\n")
        try await t.send(Data("ping".utf8))
        var reply = Data()
        while reply.count < 4 { reply += try await t.receive(maxLength: 4 - reply.count) }
        #expect(reply == Data("ping".utf8))
        await t.close()
    }
}
