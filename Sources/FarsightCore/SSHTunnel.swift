// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum SSHTunnelError: Error, LocalizedError {
    case unsupportedPlatform
    case launchFailed(String)
    case exited(String)
    case timeout

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform: return "SSH tunnels are not supported on this platform yet"
        case .launchFailed(let m): return "Could not start ssh: \(m)"
        case .exited(let m): return "SSH tunnel closed: \(m)"
        case .timeout: return "Timed out establishing the SSH tunnel"
        }
    }
}

/// An SSH local port forward (`ssh -L`) to a VNC server.
///
/// On macOS this drives the system OpenSSH client, so it honours `~/.ssh/config`,
/// ssh-agent and known_hosts. Passwords are passed through `SSH_ASKPASS`, never argv.
public final class SSHTunnel: @unchecked Sendable {
    public struct Options: Sendable {
        public var sshHost: String
        public var sshPort: UInt16 = 22
        public var username: String
        public var password: String?
        /// PEM/OpenSSH private key contents (from the key manager); written to a 0600 temp file for ssh.
        public var privateKey: Data?
        /// The VNC server as seen from the SSH host (usually 127.0.0.1).
        public var targetHost: String = "127.0.0.1"
        public var targetPort: UInt16 = 5900
        public var sshExecutable = "/usr/bin/ssh"

        public init(sshHost: String, username: String) {
            self.sshHost = sshHost
            self.username = username
        }
    }

    public let options: Options
    public private(set) var localPort: UInt16 = 0

    #if os(macOS)
    private var process: Process?
    private var tempFiles: [URL] = []
    private let stderrPipe = Pipe()
    #endif

    public init(options: Options) { self.options = options }

    /// The arguments passed to ssh (exposed for tests and diagnostics).
    public func arguments(localPort: UInt16, keyPath: String?) -> [String] {
        var args = ["-N", "-T",
                    "-L", "127.0.0.1:\(localPort):\(options.targetHost):\(options.targetPort)",
                    "-p", String(options.sshPort),
                    "-o", "ExitOnForwardFailure=yes",
                    "-o", "ServerAliveInterval=15",
                    "-o", "ServerAliveCountMax=3",
                    "-o", "StrictHostKeyChecking=accept-new",
                    "-o", "ConnectTimeout=15"]
        if options.password == nil { args += ["-o", "BatchMode=yes"] }
        else { args += ["-o", "NumberOfPasswordPrompts=1", "-o", "PreferredAuthentications=publickey,keyboard-interactive,password"] }
        if let keyPath { args += ["-i", keyPath, "-o", "IdentitiesOnly=yes"] }
        args.append(options.username.isEmpty ? options.sshHost : "\(options.username)@\(options.sshHost)")
        return args
    }

    /// Starts the tunnel and waits until the local port accepts connections.
    public func start(timeout: TimeInterval = 20) async throws -> UInt16 {
        #if os(macOS)
        let port = try Self.freeLocalPort()
        localPort = port
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("farsight-ssh-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        tempFiles.append(dir)

        var keyPath: String?
        if let key = options.privateKey {
            let url = dir.appendingPathComponent("id")
            fm.createFile(atPath: url.path, contents: key, attributes: [.posixPermissions: 0o600])
            keyPath = url.path
        }

        var env = ProcessInfo.processInfo.environment
        if let password = options.password {
            let askpass = dir.appendingPathComponent("askpass.sh")
            let script = "#!/bin/sh\nprintf '%s\\n' \"$FARSIGHT_SSH_SECRET\"\n"
            fm.createFile(atPath: askpass.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700])
            env["SSH_ASKPASS"] = askpass.path
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = env["DISPLAY"] ?? ":0"
            env["FARSIGHT_SSH_SECRET"] = password
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: options.sshExecutable)
        p.arguments = arguments(localPort: port, keyPath: keyPath)
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = stderrPipe
        do { try p.run() } catch { cleanup(); throw SSHTunnelError.launchFailed(error.localizedDescription) }
        process = p

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !p.isRunning {
                let err = String(decoding: stderrPipe.fileHandleForReading.availableData, as: UTF8.self)
                cleanup()
                throw SSHTunnelError.exited(err.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            if Self.canConnect(port: port) { return port }
            try await Task.sleep(for: .milliseconds(150))
        }
        stop()
        throw SSHTunnelError.timeout
        #else
        throw SSHTunnelError.unsupportedPlatform
        #endif
    }

    public func stop() {
        #if os(macOS)
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        cleanup()
        #endif
    }

    deinit { stop() }

    #if os(macOS)
    private func cleanup() {
        for url in tempFiles { try? FileManager.default.removeItem(at: url) }
        tempFiles.removeAll()
    }

    static func freeLocalPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SSHTunnelError.launchFailed("socket() failed") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0 && getsockname(fd, sa, &len) == 0
            }
        }
        guard ok else { throw SSHTunnelError.launchFailed("Could not reserve a local port") }
        return UInt16(bigEndian: addr.sin_port)
    }

    static func canConnect(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = port.bigEndian
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }
    #endif
}
