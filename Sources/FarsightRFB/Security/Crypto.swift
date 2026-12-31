// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

enum RFBCrypto {
    /// Classic VNC Authentication (RFC 6143 §7.2.2): DES-encrypt the 16-byte challenge
    /// with the password (truncated/padded to 8 bytes, each byte bit-reversed).
    static func vncResponse(challenge: [UInt8], password: String) throws -> [UInt8] {
        guard challenge.count == 16 else { throw RFBError.protocolViolation("VNC challenge must be 16 bytes") }
        var key = [UInt8](repeating: 0, count: 8)
        for (i, b) in Array(password.utf8.prefix(8)).enumerated() { key[i] = reverseBits(b) }
        return try ecb(algorithm: .des, key: key, input: challenge)
    }

    static func reverseBits(_ b: UInt8) -> UInt8 {
        var v = b, r: UInt8 = 0
        for _ in 0..<8 { r = (r << 1) | (v & 1); v >>= 1 }
        return r
    }

    enum Cipher { case des, aes128 }

    static func ecb(algorithm: Cipher, key: [UInt8], input: [UInt8]) throws -> [UInt8] {
        #if canImport(CommonCrypto)
        var out = [UInt8](repeating: 0, count: input.count + 16)
        var moved = 0
        let alg = algorithm == .des ? CCAlgorithm(kCCAlgorithmDES) : CCAlgorithm(kCCAlgorithmAES128)
        let status = CCCrypt(CCOperation(kCCEncrypt), alg, CCOptions(kCCOptionECBMode),
                             key, key.count, nil, input, input.count, &out, out.count, &moved)
        guard status == kCCSuccess else { throw RFBError.authenticationFailed("Cipher error \(status)") }
        return Array(out.prefix(moved))
        #else
        throw RFBError.authenticationFailed("No cipher implementation on this platform")
        #endif
    }

    static func md5(_ bytes: [UInt8]) -> [UInt8] {
        #if canImport(CryptoKit)
        return Array(Insecure.MD5.hash(data: bytes))
        #else
        fatalError("MD5 unavailable")
        #endif
    }

    static func randomBytes(_ n: Int) -> [UInt8] {
        var g = SystemRandomNumberGenerator()
        return (0..<n).map { _ in UInt8.random(in: .min ... .max, using: &g) }
    }

    /// Apple Remote Desktop authentication (security type 30).
    ///
    /// The server sends a Diffie-Hellman generator, prime and its public key. The client
    /// derives the shared secret, hashes it with MD5 to get an AES-128 key, and sends
    /// `AES-ECB(username[64] ‖ password[64])` followed by its own public key.
    static func ardResponse(generator: [UInt8], prime: [UInt8], serverPublicKey: [UInt8],
                            username: String, password: String,
                            privateKey: [UInt8]? = nil, padding: [UInt8]? = nil) throws -> (ciphertext: [UInt8], publicKey: [UInt8]) {
        let keyLength = prime.count
        let p = BigUInt(bytes: prime)
        let g = BigUInt(bytes: generator)
        let priv = BigUInt(bytes: privateKey ?? randomBytes(keyLength))
        let pub = g.power(priv, modulus: p)
        let shared = BigUInt(bytes: serverPublicKey).power(priv, modulus: p)
        let aesKey = md5(shared.bytes(length: keyLength))

        var credentials = padding ?? randomBytes(128)
        func put(_ s: String, at offset: Int) {
            let b = Array(s.utf8.prefix(63))
            for (i, c) in b.enumerated() { credentials[offset + i] = c }
            credentials[offset + b.count] = 0
        }
        put(username, at: 0)
        put(password, at: 64)
        let ciphertext = try ecb(algorithm: .aes128, key: aesKey, input: credentials)
        return (ciphertext, pub.bytes(length: keyLength))
    }
}

extension RFBCrypto {
    /// ECB decryption — used by tests to play the server side of ARD authentication.
    static func ecbDecrypt(algorithm: Cipher, key: [UInt8], input: [UInt8]) throws -> [UInt8] {
        #if canImport(CommonCrypto)
        var out = [UInt8](repeating: 0, count: input.count + 16)
        var moved = 0
        let alg = algorithm == .des ? CCAlgorithm(kCCAlgorithmDES) : CCAlgorithm(kCCAlgorithmAES128)
        let status = CCCrypt(CCOperation(kCCDecrypt), alg, CCOptions(kCCOptionECBMode),
                             key, key.count, nil, input, input.count, &out, out.count, &moved)
        guard status == kCCSuccess else { throw RFBError.authenticationFailed("Cipher error \(status)") }
        return Array(out.prefix(moved))
        #else
        throw RFBError.authenticationFailed("No cipher implementation on this platform")
        #endif
    }
}
