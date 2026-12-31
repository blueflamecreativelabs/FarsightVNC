// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Copies local files to the remote computer with `scp`, reusing the screen's SSH settings.
///
/// Screens uses Apple's proprietary transfer channel; Farsight uses the open SSH path,
/// which works with any server that runs OpenSSH (macOS Remote Login, Linux, Windows OpenSSH).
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

    /// The scp arguments for a set of files (exposed for tests).
    public func arguments(files: [URL], keyPath: String?) -> [String] {
        let host = ssh.host.isEmpty ? fallbackHost : ssh.host
        let user = ssh.username.isEmpty ? fallbackUsername : ssh.username
        var args = ["-q", "-r", "-P", String(ssh.port),
                    "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new", "-o", "ConnectTimeout=15"]
        if let keyPath { args += ["-i", keyPath, "-o", "IdentitiesOnly=yes"] }
        args += files.map(\.path)
        let dir = ssh.uploadDirectory.isEmpty ? "" : ssh.uploadDirectory + "/"
        args.append("\(user.isEmpty ? "" : user + "@")\(host):\(dir)")
        return args
    }

    public func run(files: [URL], privateKey: Data?) async throws {
        #if os(macOS)
        var keyURL: URL?
        if let privateKey {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("farsight-scp-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: url.path, contents: privateKey, attributes: [.posixPermissions: 0o600])
            keyURL = url
        }
        defer { if let keyURL { try? FileManager.default.removeItem(at: keyURL) } }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments(files: files, keyPath: keyURL?.path)
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            p.terminationHandler = { _ in c.resume() }
            if !p.isRunning { p.terminationHandler = nil; c.resume() }
        }
        guard p.terminationStatus == 0 else {
            let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw SSHTunnelError.exited(message.isEmpty ? "scp exited with \(p.terminationStatus)" : message)
        }
        #else
        throw SSHTunnelError.unsupportedPlatform
        #endif
    }
}
