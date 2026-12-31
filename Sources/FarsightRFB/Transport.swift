// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(Network)
import Network
#endif

/// A bidirectional byte pipe to an RFB server.
///
/// FarsightRFB is transport-agnostic: TCP, an SSH-forwarded local port, a relay,
/// or an in-memory pipe for tests all conform to this protocol.
public protocol RFBTransport: Sendable {
    /// Returns up to `maxLength` bytes. Returns an empty `Data` only when the peer closed.
    func receive(maxLength: Int) async throws -> Data
    func send(_ data: Data) async throws
    func close() async
}

#if canImport(Network)
/// TCP transport built on Network.framework. Accepts host/port or Bonjour endpoints.
public final class NetworkTransport: RFBTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "farsight.transport")

    public convenience init(host: String, port: UInt16) {
        self.init(endpoint: .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 5900))
    }

    public init(endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // Detect a dead peer (sleep, Wi-Fi change, half-open TCP) in ~45 s, not ~10 min.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
    }

    /// Connects to a Unix-domain socket (the local end of an SSH forward).
    public init(unixSocketPath path: String) {
        connection = NWConnection(to: .unix(path: path), using: .tcp)
    }

    /// A description of a Network.framework error that keeps the cause recognizable.
    static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "Connection refused"
            case .ETIMEDOUT: return "Connection timed out"
            case .EHOSTUNREACH, .ENETUNREACH: return "Host unreachable"
            case .EHOSTDOWN: return "Host is down"
            case .ECONNRESET: return "Connection reset by the server"
            default: return error.localizedDescription
            }
        case .dns(let code):
            return code == -65570 ? "Local network access denied by policy" : "Host name not known (DNS error \(code))"
        default:
            return error.localizedDescription
        }
    }

    /// Opens the connection, failing after `timeout` seconds. While there is no usable network
    /// path (Wi-Fi roaming, waking from sleep, a VPN coming up) it waits up to `waitingGrace`
    /// seconds for one instead of failing at once; a refused connection still fails immediately.
    public func open(timeout: TimeInterval = 15, waitingGrace: TimeInterval = 6) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if once.take() { cont.resume() }
                case .failed(let error):
                    if once.take() { cont.resume(throwing: RFBError.connectionFailed(Self.describe(error))) }
                case .waiting(let error):
                    if case .posix(.ECONNREFUSED) = error {
                        if once.take() {
                            self?.connection.cancel()
                            cont.resume(throwing: RFBError.connectionFailed(Self.describe(error)))
                        }
                    } else {
                        self?.queue.asyncAfter(deadline: .now() + waitingGrace) { [weak self] in
                            if once.take() {
                                self?.connection.cancel()
                                cont.resume(throwing: RFBError.connectionFailed(Self.describe(error)))
                            }
                        }
                    }
                case .cancelled:
                    if once.take() { cont.resume(throwing: RFBError.closed) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                if once.take() {
                    self?.connection.cancel()
                    cont.resume(throwing: RFBError.connectionFailed("Connection timed out after \(Int(timeout))s"))
                }
            }
        }
    }

    public func receive(maxLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: RFBError.connectionFailed(Self.describe(error)))
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(returning: Data())
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    public func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: RFBError.connectionFailed(Self.describe(error)))
                } else {
                    cont.resume()
                }
            })
        }
    }

    public func close() async {
        connection.cancel()
    }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
#endif
