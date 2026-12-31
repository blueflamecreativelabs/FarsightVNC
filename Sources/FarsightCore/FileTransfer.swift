// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Copies local files to the remote computer with `scp`, reusing the computer's SSH settings.
///
/// Farsight uses the open SSH path, which works with any server that runs OpenSSH
/// (macOS Remote Login, Linux, Windows OpenSSH). Host keys must already be verified (connecting
/// once through the SSH tunnel does that), so an upload never trusts a new key silently.
public struct SCPUpload: Sendable {
    public var ssh: SSHTunnelSettings
    public var fallbackHost: String
    public var fallbackUsername: String
    public var executable = "/usr/bin/scp"

    public init(ssh: SSHTunnelSettings, fallbackHost: String, fallbackUsername: String) {
        self.ssh = ssh
        self.fallbackHost = fallbackHost
        self.fallbackUsername = fallbackUsername
    }

    var host: String { ssh.host.isEmpty ? fallbackHost : ssh.host }
    var user: String { ssh.username.isEmpty ? fallbackUsername : ssh.username }

    /// The scp arguments for a set of files (exposed for tests).
    public func arguments(files: [URL], keyPath: String?) -> [String] {
        var args = ["-q", "-r", "-P", String(ssh.port),
                    "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=15"]
        args += SSHValidation.hardeningOptions.filter { $0 != "-a" && $0 != "-x" } // scp has no -a/-x
        if let keyPath { args += ["-i", keyPath, "-o", "IdentitiesOnly=yes"] }
        args.append("--")
        args += files.map(\.path)
        let dir = ssh.uploadDirectory.isEmpty ? "" : ssh.uploadDirectory + "/"
        let hostPart = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        args.append("\(user.isEmpty ? "" : user + "@")\(hostPart):\(dir)")
        return args
    }

    public func run(files: [URL], privateKey: Data?) async throws {
        #if os(macOS)
        try SSHValidation.check(host: host, username: user)
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(SSHTunnel.directoryPrefix + "scp-" + UUID().uuidString.prefix(8), isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        StagingOwner.mark(dir)
        defer { try? fm.removeItem(at: dir) }
        var keyPath: String?
        if let privateKey {
            let url = dir.appendingPathComponent("id")
            fm.createFile(atPath: url.path, contents: privateKey, attributes: [.posixPermissions: 0o600])
            keyPath = url.path
        }
        let r = try await ProcessRunner.run(executable, arguments(files: files, keyPath: keyPath))
        guard r.status == 0 else {
            let message = SSHTunnel.summarize(r.stderr)
            if r.stderr.contains("Host key verification failed") {
                throw SSHTunnelError.exited("The host key isn't verified yet. Connect to this computer once over SSH, then try again.")
            }
            throw SSHTunnelError.exited(r.stderr.isEmpty ? "scp exited with \(r.status)" : message)
        }
        #else
        throw SSHTunnelError.unsupportedPlatform
        #endif
    }
}
