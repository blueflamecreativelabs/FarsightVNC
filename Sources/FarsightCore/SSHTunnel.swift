// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum SSHTunnelError: Error, LocalizedError, Equatable {
    case unsupportedPlatform
    case invalidHost(String)
    case invalidUsername(String)
    case launchFailed(String)
    case exited(String)
    case timeout
    /// The SSH server's host key is not in known_hosts yet; the user must approve it.
    case unknownHostKey(HostKeyPrompt)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform: return "SSH tunnels are only available in Farsight for Mac."
        case .invalidHost(let h): return "“\(h)” is not a valid SSH host name."
        case .invalidUsername(let u): return "“\(u)” is not a valid SSH user name."
        case .launchFailed(let m): return "Could not start ssh: \(m)"
        case .exited(let m): return "The SSH connection closed: \(m)"
        case .timeout: return "Timed out establishing the SSH tunnel."
        case .unknownHostKey(let p): return "The SSH host key for \(p.host) has not been verified yet."
        }
    }
}

/// A first-contact SSH host key awaiting the user's approval.
public struct HostKeyPrompt: Sendable, Equatable, Hashable {
    /// The name ssh records in known_hosts (after `~/.ssh/config` HostName / HostKeyAlias).
    public var host: String
    public var port: UInt16
    /// Human-readable fingerprints, e.g. "ED25519 SHA256:…".
    public var fingerprints: [String]
    /// The exact `ssh-keyscan` lines that will be added to known_hosts if approved.
    public var knownHostsLines: [String]
}

/// Input validation for anything that ends up on an ssh/scp command line.
public enum SSHValidation {
    /// Host names, IPv4 and (bracketed or bare) IPv6 literals. Never starts with "-".
    public static func isValidHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253, host.first != "-" else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:%[]")
        return host.unicodeScalars.allSatisfy(allowed.contains)
    }

    /// POSIX-ish user names (also Windows/AD "first.last"). Never starts with "-".
    public static func isValidUsername(_ user: String) -> Bool {
        guard !user.isEmpty else { return true }
        guard user.count <= 64, let first = user.unicodeScalars.first, first != "-" else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return user.unicodeScalars.allSatisfy(allowed.contains)
    }

    static func check(host: String, username: String) throws {
        guard isValidHost(host) else { throw SSHTunnelError.invalidHost(host) }
        guard isValidUsername(username) else { throw SSHTunnelError.invalidUsername(username) }
    }

    /// Options that stop a hostile server (or a hostile link) from reaching anything beyond the
    /// one forward we ask for, regardless of what `~/.ssh/config` says.
    static let hardeningOptions = [
        "-a", "-x",
        "-o", "ForwardAgent=no",
        "-o", "ForwardX11=no",
        "-o", "PermitLocalCommand=no",
    ]

    /// A minimal environment for ssh/scp children: no inherited secrets.
    static func environment(extra: [String: String] = [:]) -> [String: String] {
        let parent = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]
        for k in ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "LANG", "SSH_AUTH_SOCK"] { env[k] = parent[k] }
        env["PATH"] = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        return env.merging(extra) { _, new in new }
    }
}

/// An SSH forward (`ssh -L`) to a VNC server.
///
/// On macOS this drives the system OpenSSH client, so it honours `~/.ssh/config`, ssh-agent and
/// known_hosts. The forward listens on a Unix socket inside a private 0700 directory, so no
/// other local process can race for, or impersonate, the listening end. Passwords travel
/// through `SSH_ASKPASS`, never argv; private keys exist on disk only until the tunnel is up.
public final class SSHTunnel: @unchecked Sendable {
    public struct Options: Sendable {
        public var sshHost: String
        public var sshPort: UInt16 = 22
        public var username: String
        public var password: String?
        /// PEM/OpenSSH private key contents (from the key manager).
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
    /// The Unix socket the forward listens on, once started.
    public private(set) var socketPath: String?

    #if os(macOS)
    private var process: Process?
    private var directory: URL?
    private let stderrPipe = Pipe()
    #endif

    public init(options: Options) { self.options = options }

    static let directoryPrefix = "farsight-ssh-"

    /// The arguments passed to ssh (exposed for tests and diagnostics).
    public func arguments(socketPath: String, keyPath: String?) -> [String] {
        var args = ["-N", "-T",
                    "-L", "\(socketPath):\(options.targetHost):\(options.targetPort)",
                    "-p", String(options.sshPort),
                    "-o", "ExitOnForwardFailure=yes",
                    "-o", "StreamLocalBindMask=0177",
                    "-o", "StreamLocalBindUnlink=yes",
                    "-o", "ServerAliveInterval=15",
                    "-o", "ServerAliveCountMax=3",
                    "-o", "StrictHostKeyChecking=yes",
                    "-o", "ConnectTimeout=15"]
        args += SSHValidation.hardeningOptions
        if options.password == nil { args += ["-o", "BatchMode=yes"] }
        else { args += ["-o", "NumberOfPasswordPrompts=1", "-o", "PreferredAuthentications=publickey,keyboard-interactive,password"] }
        if let keyPath { args += ["-i", keyPath, "-o", "IdentitiesOnly=yes"] }
        if !options.username.isEmpty { args += ["-l", options.username] }
        args += ["--", options.sshHost]
        return args
    }

    /// Starts the tunnel and waits until the forward accepts connections.
    /// - Returns: the Unix socket path to connect to.
    public func start(timeout: TimeInterval = 25) async throws -> String {
        #if os(macOS)
        try SSHValidation.check(host: options.sshHost, username: options.username)
        try await HostKeys.requireKnown(host: options.sshHost, port: options.sshPort, username: options.username)

        let fm = FileManager.default
        // Keep the path short: sun_path is limited to 104 bytes.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(Self.directoryPrefix + UUID().uuidString.prefix(8), isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        directory = dir
        let socket = dir.appendingPathComponent("vnc.sock").path

        var keyURL: URL?
        if let key = options.privateKey {
            let url = dir.appendingPathComponent("id")
            guard fm.createFile(atPath: url.path, contents: key, attributes: [.posixPermissions: 0o600]) else {
                cleanup(); throw SSHTunnelError.launchFailed("Could not stage the private key")
            }
            keyURL = url
        }

        var extra: [String: String] = [:]
        if let password = options.password {
            let askpass = dir.appendingPathComponent("askpass")
            let script = "#!/bin/sh\nprintf '%s\\n' \"$FARSIGHT_SSH_SECRET\"\n"
            fm.createFile(atPath: askpass.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700])
            extra = ["SSH_ASKPASS": askpass.path, "SSH_ASKPASS_REQUIRE": "force", "FARSIGHT_SSH_SECRET": password]
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: options.sshExecutable)
        p.arguments = arguments(socketPath: socket, keyPath: keyURL?.path)
        p.environment = SSHValidation.environment(extra: extra)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = stderrPipe
        do { try p.run() } catch { cleanup(); throw SSHTunnelError.launchFailed(error.localizedDescription) }
        process = p
        // Lets the next launch reap this ssh if Farsight crashes before stop().
        try? String(p.processIdentifier).write(to: dir.appendingPathComponent("pid"), atomically: true, encoding: .utf8)

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !p.isRunning {
                let err = String(decoding: stderrPipe.fileHandleForReading.availableData, as: UTF8.self)
                cleanup()
                throw SSHTunnelError.exited(Self.summarize(err))
            }
            if Self.canConnect(unixSocket: socket) {
                // ssh has authenticated; the key file is no longer needed on disk.
                if let keyURL { try? fm.removeItem(at: keyURL) }
                try? fm.removeItem(at: dir.appendingPathComponent("askpass"))
                socketPath = socket
                return socket
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        stop()
        throw SSHTunnelError.timeout
        #else
        throw SSHTunnelError.unsupportedPlatform
        #endif
    }

    /// Whether the ssh process is still running.
    public var isRunning: Bool {
        #if os(macOS)
        return process?.isRunning ?? false
        #else
        return false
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

    /// Keeps the most useful line of ssh's stderr (it prints banners and warnings too).
    static func summarize(_ stderr: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.hasPrefix("Warning: Permanently added") }
        if let changed = lines.first(where: { $0.contains("HOST IDENTIFICATION HAS CHANGED") }) { return changed.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")) }
        return lines.last?.trimmingCharacters(in: .whitespaces) ?? "ssh exited"
    }

    #if os(macOS)
    private func cleanup() {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        socketPath = nil
    }

    /// Terminates ssh processes and deletes staging directories left behind by a previous run
    /// that crashed or was force-quit. Call once at launch.
    public static func reapStale() {
        let fm = FileManager.default
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for dir in entries where dir.lastPathComponent.hasPrefix(directoryPrefix) {
            if let text = try? String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1,
               executablePath(of: pid) == "/usr/bin/ssh" {
                kill(pid, SIGTERM)
            }
            try? fm.removeItem(at: dir)
        }
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(cString: buf)
    }

    static func canConnect(unixSocket path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }
    #endif
}

/// known_hosts management: Farsight never lets ssh silently trust a new host key.
public enum HostKeys {
    #if os(macOS)
    /// Throws `.unknownHostKey` with fingerprints when `host` has no known_hosts entry yet.
    static func requireKnown(host: String, port: UInt16, username: String) async throws {
        let resolved = try await resolve(host: host, port: port, username: username)
        if try await isKnown(name: resolved.keyName, port: resolved.port) { return }
        throw SSHTunnelError.unknownHostKey(try await scan(host: resolved.hostname, keyName: resolved.keyName, port: resolved.port))
    }

    /// Applies `~/.ssh/config` (HostName, Port, HostKeyAlias) the way ssh itself will.
    static func resolve(host: String, port: UInt16, username: String) async throws -> (hostname: String, keyName: String, port: UInt16) {
        var args = ["-G", "-p", String(port)]
        if !username.isEmpty { args += ["-l", username] }
        args += ["--", host]
        let r = try await ProcessRunner.run("/usr/bin/ssh", args)
        var hostname = host, alias: String?, p = port
        for line in r.stdout.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "hostname": hostname = parts[1]
            case "hostkeyalias": alias = parts[1]
            case "port": p = UInt16(parts[1]) ?? port
            default: break
            }
        }
        guard SSHValidation.isValidHost(hostname) else { throw SSHTunnelError.invalidHost(hostname) }
        return (hostname, alias ?? hostname, p)
    }

    static func knownHostsName(_ name: String, port: UInt16) -> String { port == 22 ? name : "[\(name)]:\(port)" }

    static func isKnown(name: String, port: UInt16) async throws -> Bool {
        let r = try await ProcessRunner.run("/usr/bin/ssh-keygen", ["-F", knownHostsName(name, port: port)])
        return r.status == 0 && !r.stdout.isEmpty
    }

    static func scan(host: String, keyName: String, port: UInt16) async throws -> HostKeyPrompt {
        let r = try await ProcessRunner.run("/usr/bin/ssh-keyscan", ["-T", "8", "-p", String(port), "--", host])
        var lines = r.stdout.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") && !$0.isEmpty }
        guard !lines.isEmpty else {
            throw SSHTunnelError.exited("Could not reach \(host):\(port) to read its host key")
        }
        // Record the keys under the name ssh will look up (alias / bracketed port).
        let recordName = knownHostsName(keyName, port: port)
        lines = lines.compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            return parts.count == 2 ? "\(recordName) \(parts[1])" : nil
        }
        let fp = try await ProcessRunner.run("/usr/bin/ssh-keygen", ["-l", "-f", "-"], stdin: Data(lines.joined(separator: "\n").utf8))
        let fingerprints = fp.stdout.split(separator: "\n").map { line -> String in
            // "256 SHA256:abc… [host]:port (ED25519)" → "ED25519  SHA256:abc…"
            let f = line.split(separator: " ")
            guard f.count >= 2 else { return String(line) }
            let type = f.last.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "()")) } ?? ""
            return "\(type)  \(f[1])"
        }
        return HostKeyPrompt(host: keyName, port: port, fingerprints: fingerprints, knownHostsLines: lines)
    }

    /// Appends the approved keys to `~/.ssh/known_hosts`.
    public static func trust(_ prompt: HostKeyPrompt) throws {
        let fm = FileManager.default
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let file = dir.appendingPathComponent("known_hosts")
        if !fm.fileExists(atPath: file.path) {
            fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((prompt.knownHostsLines.joined(separator: "\n") + "\n").utf8))
    }
    #else
    public static func trust(_ prompt: HostKeyPrompt) throws { throw SSHTunnelError.unsupportedPlatform }
    #endif
}

#if os(macOS)
/// Runs a short-lived helper process and collects its output.
enum ProcessRunner {
    struct Result: Sendable { var status: Int32; var stdout: String; var stderr: String }

    static func run(_ executable: String, _ arguments: [String], stdin: Data? = nil,
                    environment: [String: String] = SSHValidation.environment()) async throws -> Result {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: executable)
                p.arguments = arguments
                p.environment = environment
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                if let stdin {
                    let inPipe = Pipe()
                    p.standardInput = inPipe
                    do { try p.run() } catch { cont.resume(throwing: SSHTunnelError.launchFailed(error.localizedDescription)); return }
                    inPipe.fileHandleForWriting.write(stdin)
                    try? inPipe.fileHandleForWriting.close()
                } else {
                    p.standardInput = FileHandle.nullDevice
                    do { try p.run() } catch { cont.resume(throwing: SSHTunnelError.launchFailed(error.localizedDescription)); return }
                }
                // Drain stderr concurrently so neither pipe can fill up and stall the child.
                final class Box: @unchecked Sendable { var data = Data() }
                let errBox = Box()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { errBox.data = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                let errData = errBox.data
                p.waitUntilExit()
                cont.resume(returning: Result(status: p.terminationStatus,
                                              stdout: String(decoding: outData, as: UTF8.self),
                                              stderr: String(decoding: errData, as: UTF8.self)))
            }
        }
    }
}
#endif
