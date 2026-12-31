// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public enum RFBError: Error, Equatable, Sendable, LocalizedError {
    case connectionFailed(String)
    case unsupportedVersion(String)
    case serverRefused(String)
    case noSupportedSecurityType([UInt8])
    /// The server requires credentials that were not supplied.
    case credentialsRequired(needsUsername: Bool)
    case authenticationFailed(String)
    /// The server only offered an authentication method this connection refuses to use
    /// (a possible downgrade or impersonation). The message explains what to change.
    case insecureAuthentication(String)
    case protocolViolation(String)
    case unsupportedEncoding(Int32)
    case closed

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): return "Connection failed: \(m)"
        case .unsupportedVersion(let v): return "Unsupported RFB protocol version \(v)"
        case .serverRefused(let r): return "The server refused the connection: \(r)"
        case .noSupportedSecurityType(let t): return "No supported security type (server offered \(t))"
        case .credentialsRequired(let u): return u ? "A username and password are required" : "A password is required"
        case .authenticationFailed(let r): return "Authentication failed: \(r)"
        case .insecureAuthentication(let m): return m
        case .protocolViolation(let m): return "Protocol error: \(m)"
        case .unsupportedEncoding(let e): return "Server sent unsupported encoding \(e)"
        case .closed: return "The connection was closed"
        }
    }
}
