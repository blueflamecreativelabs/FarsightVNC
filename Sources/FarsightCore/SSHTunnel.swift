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
        case .exited(let m): return "The SSH connection closed. ssh reported: “\(m)”"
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
    /// Where ssh reads known hosts from (`UserKnownHostsFile`); the first one is written.
    public var knownHostsFiles: [String] = []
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
        /// Offer only the key Farsight passes (never ssh-agent or ~/.ssh identities). Used for
        /// computers the user hasn't saved, so a link can't make the server see every key.
        public var restrictIdentities = false

        public init(sshHost: String, username: String) {
            self.sshHost = sshHost
            self.username = username
        }
    }

    public let options: Options
    /// The Unix socket the forward listens on, once started.
    public var socketPath: String? { lock.withLock { _socketPath } }

    // `stop()` may be called from any thread while `start()` is still running (Cancel), so the
    // mutable state is guarded by `lock`.
    private let lock = NSLock()
    private var _socketPath: String?
    private var stopped = false
    #if os(macOS)
    private var process: Process?
    private var directory: URL?
    private let stderrPipe = Pipe()
    /// The tail of ssh's stderr. Drained continuously: an undrained pipe fills after ~64 KB
    /// (e.g. repeated "channel open failed") and ssh would block, hanging the tunnel.
    private var stderrTail = Data()
    #endif

    public init(options: Options) { self.options = options }

    static let directoryPrefix = "farsight-ssh-"

    /// The arguments passed to ssh (exposed for tests and diagnostics).
    public func arguments(socketPath: String, keyPath: String?) -> [String] {
        // For computers the user hasn't saved, ignore ~/.ssh/config entirely: a `Host *` block
        // could otherwise add identities, certificates, forwards or a ProxyCommand for a host
        // that only a link named.
        var args = options.restrictIdentities ? ["-F", "none"] : []
        args += ["-N", "-T",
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
        else if options.restrictIdentities {
            args += ["-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none", "-o", "IdentityFile=none"]
        }
        if options.restrictIdentities { args += ["-o", HostKeys.isolatedKnownHostsOption] }
        if !options.username.isEmpty { args += ["-l", options.username] }
        args += ["--", options.sshHost]
        return args
    }

    /// Starts the tunnel and waits until the forward accepts connections.
    /// - Returns: the Unix socket path to connect to.
    public func start(timeout: TimeInterval = 25) async throws -> String {
        #if os(macOS)
        try SSHValidation.check(host: options.sshHost, username: options.username)
        let resolved = try await HostKeys.requireKnown(host: options.sshHost, port: options.sshPort, username: options.username,
                                                       ignoreConfig: options.restrictIdentities)

        let fm = FileManager.default
        // Keep the path short: sun_path is limited to 104 bytes.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(Self.directoryPrefix + UUID().uuidString.prefix(8), isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        StagingOwner.mark(dir)
        let wasStopped = lock.withLock { () -> Bool in
            if !stopped { directory = dir }
            return stopped
        }
        if wasStopped { try? fm.removeItem(at: dir); throw CancellationError() }
        let socket = dir.appendingPathComponent("vnc.sock").path

        var keyURL: URL?
        if let key = options.privateKey {
            let url = dir.appendingPathComponent("id")
            guard fm.createFile(atPath: url.path, contents: key, attributes: [.posixPermissions: 0o600]) else {
                cleanup(); throw stagingFailure("Could not stage the private key")
            }
            keyURL = url
        }

        var extra: [String: String] = [:]
        if let password = options.password {
            // The secret sits in a 0600 file in the private directory and is deleted once ssh
            // has authenticated, so it never lingers in the long-lived ssh's environment.
            let secret = dir.appendingPathComponent("secret")
            let askpass = dir.appendingPathComponent("askpass")
            guard !secret.path.contains("'") else { cleanup(); throw SSHTunnelError.launchFailed("Unsupported temporary directory") }
            guard fm.createFile(atPath: secret.path, contents: Data(password.utf8), attributes: [.posixPermissions: 0o600]) else {
                cleanup(); throw stagingFailure("Could not stage the password")
            }
            // Answer only this server's password prompt ("user@host's password:" or
            // "(user@host) Password:"), never a ProxyJump host's. Host names and user names are
            // validated to a safe character set before they get here.
            let names = Set([options.sshHost, resolved.hostname, resolved.keyName])
            let patterns = names.flatMap { ["*\"@\($0)'s password\"*", "*\"@\($0))\"*"] }.joined(separator: "|")
            let script = "#!/bin/sh\ncase \"$1\" in\n\(patterns)) exec /bin/cat '\(secret.path)' ;;\nesac\nexit 1\n"
            fm.createFile(atPath: askpass.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700])
            extra = ["SSH_ASKPASS": askpass.path, "SSH_ASKPASS_REQUIRE": "force"]
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: options.sshExecutable)
        p.arguments = arguments(socketPath: socket, keyPath: keyURL?.path)
        p.environment = SSHValidation.environment(extra: extra)
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = stderrPipe
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self else { return }
            if chunk.isEmpty { h.readabilityHandler = nil; return }
            self.lock.withLock {
                self.stderrTail.append(chunk)
                if self.stderrTail.count > 16_384 { self.stderrTail.removeFirst(self.stderrTail.count - 16_384) }
            }
        }
        do { try p.run() } catch { cleanup(); throw SSHTunnelError.launchFailed(error.localizedDescription) }
        // Lets the next launch reap this ssh if Farsight crashes before stop().
        StagingOwner.recordChild(p.processIdentifier, in: dir)
        if lock.withLock({ () -> Bool in if !stopped { process = p }; return stopped }) {
            p.terminate(); cleanup(); throw CancellationError()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled || lock.withLock({ stopped }) { stop(); throw CancellationError() }
            if !p.isRunning {
                try? await Task.sleep(for: .milliseconds(50)) // let the handler collect the last lines
                let err = String(decoding: lock.withLock { stderrTail }, as: UTF8.self)
                cleanup()
                throw SSHTunnelError.exited(Self.summarize(err))
            }
            if Self.canConnect(unixSocket: socket) {
                // ssh has authenticated; the key file is no longer needed on disk.
                if let keyURL { try? fm.removeItem(at: keyURL) }
                try? fm.removeItem(at: dir.appendingPathComponent("askpass"))
                try? fm.removeItem(at: dir.appendingPathComponent("secret"))
                lock.withLock { _socketPath = socket }
                return socket
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { stop(); throw error }
        }
        stop()
        throw SSHTunnelError.timeout
        #else
        throw SSHTunnelError.unsupportedPlatform
        #endif
    }

    /// A staging write failed: report Cancel as cancellation (stop() removed the directory),
    /// anything else as a launch failure.
    private func stagingFailure(_ message: String) -> Error {
        lock.withLock { stopped } ? CancellationError() : SSHTunnelError.launchFailed(message)
    }

    /// Whether the ssh process is still running.
    public var isRunning: Bool {
        #if os(macOS)
        return lock.withLock { process }?.isRunning ?? false
        #else
        return false
        #endif
    }

    /// Stops the tunnel. Safe to call from any thread, including while `start()` is running:
    /// the pending start then fails with `CancellationError`.
    public func stop() {
        #if os(macOS)
        let p = lock.withLock { () -> Process? in
            stopped = true
            defer { process = nil }
            return process
        }
        if let p, p.isRunning { p.terminate() }
        cleanup()
        #endif
    }

    deinit {
        #if os(macOS)
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        #endif
        stop()
    }

    /// Keeps the most useful line of ssh's stderr (it prints banners and warnings too).
    /// The line of ssh's stderr worth showing. stderr also carries server-sent text (banners,
    /// disconnect reasons), so the result is sanitized and attributed by callers, and the
    /// "host key changed" alarm is recognised only in ssh's own `@`-framed block.
    static func summarize(_ stderr: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.hasPrefix("Warning: Permanently added") }
        let line: String
        if let changed = lines.first(where: { $0.hasPrefix("@") && $0.hasSuffix("@") && $0.contains("HOST IDENTIFICATION HAS CHANGED") }) {
            line = changed.trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        } else {
            line = lines.last?.trimmingCharacters(in: .whitespaces) ?? "ssh exited"
        }
        let clean = ServerText.sanitize(line, limit: 160)
        return clean.isEmpty ? "ssh exited" : clean
    }

    #if os(macOS)
    private func cleanup() {
        let dir = lock.withLock { () -> URL? in
            defer { directory = nil; _socketPath = nil }
            return directory
        }
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    /// Terminates ssh processes and deletes staging directories left behind by a Farsight
    /// process (app or CLI) that crashed or was force-quit. Call once at launch.
    ///
    /// Only directories whose owning process is gone are touched, and an ssh is signalled only
    /// if its pid still belongs to the very process that was started (same start time), so
    /// another running instance's tunnels and unrelated reused pids are left alone.
    public static func reapStale() {
        let fm = FileManager.default
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for dir in entries where dir.lastPathComponent.hasPrefix(directoryPrefix) {
            guard let owner = StagingOwner.read(dir) else {
                // No owner record: a crash before it was written, or a build from before
                // records existed. It may hold a key or password, so remove it once it's
                // clearly abandoned (a live run writes the record within milliseconds).
                let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, Date().timeIntervalSince(modified) > 86_400 { try? fm.removeItem(at: dir) }
                continue
            }
            if StagingOwner.isAlive(owner.owner) { continue }
            if let child = owner.child, StagingOwner.isAlive(child),
               StagingOwner.executablePath(of: child.pid) == "/usr/bin/ssh" {
                kill(child.pid, SIGTERM)
            }
            try? fm.removeItem(at: dir)
        }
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

#if os(macOS)
/// Ownership records for staging directories, so cleanup can tell a crashed run's leftovers
/// from another live instance's working files.
enum StagingOwner {
    struct ProcessID: Equatable { var pid: pid_t; var start: UInt64 }
    struct Record { var owner: ProcessID; var child: ProcessID? }

    static func startTime(of pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    /// True when `id` names a running process that is the one recorded (not a reused pid).
    static func isAlive(_ id: ProcessID) -> Bool {
        guard id.pid > 1, kill(id.pid, 0) == 0 || errno == EPERM else { return false }
        return startTime(of: id.pid) == id.start
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(decoding: buf.prefix(Int(n)), as: UTF8.self)
    }

    private static func line(_ id: ProcessID) -> String { "\(id.pid) \(id.start)" }
    private static func parse(_ s: Substring) -> ProcessID? {
        let f = s.split(separator: " ")
        guard f.count == 2, let p = pid_t(f[0]), let t = UInt64(f[1]) else { return nil }
        return ProcessID(pid: p, start: t)
    }

    static func mark(_ dir: URL) {
        let me = getpid()
        guard let start = startTime(of: me) else { return }
        try? line(ProcessID(pid: me, start: start)).write(to: dir.appendingPathComponent("owner"), atomically: true, encoding: .utf8)
    }

    static func recordChild(_ pid: pid_t, in dir: URL) {
        guard let start = startTime(of: pid) else { return }
        try? line(ProcessID(pid: pid, start: start)).write(to: dir.appendingPathComponent("pid"), atomically: true, encoding: .utf8)
    }

    static func read(_ dir: URL) -> Record? {
        guard let o = try? String(contentsOf: dir.appendingPathComponent("owner"), encoding: .utf8),
              let owner = parse(Substring(o.trimmingCharacters(in: .whitespacesAndNewlines))) else { return nil }
        let c = (try? String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8))
            .flatMap { parse(Substring($0.trimmingCharacters(in: .whitespacesAndNewlines))) }
        return Record(owner: owner, child: c)
    }
}
#endif

/// known_hosts management: Farsight never lets ssh silently trust a new host key.
public enum HostKeys {
    #if os(macOS)
    /// Throws `.unknownHostKey` with fingerprints when `host` has no known_hosts entry yet.
    @discardableResult
    static func requireKnown(host: String, port: UInt16, username: String, ignoreConfig: Bool = false) async throws -> Resolved {
        let resolved = try await resolve(host: host, port: port, username: username, ignoreConfig: ignoreConfig)
        if try await isKnown(name: resolved.keyName, port: resolved.port, files: resolved.knownHostsFiles) { return resolved }
        var prompt = try await scan(host: resolved.hostname, keyName: resolved.keyName, port: resolved.port)
        prompt.knownHostsFiles = resolved.knownHostsFiles
        throw SSHTunnelError.unknownHostKey(prompt)
    }

    typealias Resolved = (hostname: String, keyName: String, port: UInt16, knownHostsFiles: [String])

    /// Applies `~/.ssh/config` (HostName, Port, HostKeyAlias, UserKnownHostsFile) the way ssh
    /// itself will.
    static func resolve(host: String, port: UInt16, username: String, ignoreConfig: Bool = false) async throws -> Resolved {
        var args = (ignoreConfig ? ["-F", "none", "-o", isolatedKnownHostsOption] : []) + ["-G", "-p", String(port)]
        if !username.isEmpty { args += ["-l", username] }
        args += ["--", host]
        let r = try await ProcessRunner.run("/usr/bin/ssh", args)
        var hostname = host, alias: String?, p = port, files: [String] = []
        for line in r.stdout.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "hostname": hostname = parts[1]
            case "hostkeyalias": alias = parts[1]
            case "port": p = UInt16(parts[1]) ?? port
            case "userknownhostsfile":
                // ssh -G prints the list space-separated and unquoted: rejoin tokens that don't
                // start a new path ("/", "~") so paths containing spaces survive.
                var joined: [String] = []
                for token in parts[1].split(separator: " ").map(String.init) {
                    if let last = joined.last, !(token.hasPrefix("/") || token.hasPrefix("~")) {
                        joined[joined.count - 1] = last + " " + token
                    } else { joined.append(token) }
                }
                files = joined.map(expandTilde)
            default: break
            }
        }
        guard SSHValidation.isValidHost(hostname) else { throw SSHTunnelError.invalidHost(hostname) }
        if files.isEmpty { files = [defaultKnownHostsFile] }
        if files.allSatisfy({ $0 == "/dev/null" }) {
            throw SSHTunnelError.exited("Your ssh configuration sets UserKnownHostsFile to /dev/null, so Farsight can't remember this server's key. Remove that setting for this host.")
        }
        return (hostname, alias ?? hostname, p, files)
    }

    static var defaultKnownHostsFile: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/known_hosts").path
    }

    static func expandTilde(_ path: String) -> String {
        guard path.hasPrefix("~/") else { return path }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(String(path.dropFirst(2))).path
    }

    static func knownHostsName(_ name: String, port: UInt16) -> String { port == 22 ? name : "[\(name)]:\(port)" }

    static func isKnown(name: String, port: UInt16, files: [String]) async throws -> Bool {
        for file in files where FileManager.default.fileExists(atPath: file) {
            let r = try await ProcessRunner.run("/usr/bin/ssh-keygen", ["-F", knownHostsName(name, port: port), "-f", file])
            if r.status == 0 && !r.stdout.isEmpty { return true }
        }
        return false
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

    /// Appends the approved keys to the user's known_hosts (the first `UserKnownHostsFile`).
    public static func trust(_ prompt: HostKeyPrompt) throws {
        let fm = FileManager.default
        let file = URL(fileURLWithPath: prompt.knownHostsFiles.first ?? defaultKnownHostsFile)
        let dir = file.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if !fm.fileExists(atPath: file.path) {
            fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forUpdating: file)
        defer { try? handle.close() }
        let end = try handle.seekToEnd()
        // Never glue the new entry onto an existing last line that lacks its newline.
        var prefix = ""
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if handle.readData(ofLength: 1) != Data("\n".utf8) { prefix = "\n" }
            try handle.seekToEnd()
        }
        try handle.write(contentsOf: Data((prefix + prompt.knownHostsLines.joined(separator: "\n") + "\n").utf8))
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

extension HostKeys {
    /// Host keys approved for computers opened from links (unsaved, `-F none`) go to a file only
    /// Farsight reads, so one click on a link never makes ssh, git and other tools trust a key
    /// system-wide. The user's own known_hosts is still consulted.
    static var isolatedKnownHostsFile: String {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh/farsight_known_hosts").path
    }

    static var isolatedKnownHostsOption: String {
        func q(_ p: String) -> String { p.contains(" ") ? "\"\(p)\"" : p }
        return "UserKnownHostsFile=\(q(isolatedKnownHostsFile)) \(q(userKnownHostsFile))"
    }

    static var userKnownHostsFile: String {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh/known_hosts").path
    }
}
