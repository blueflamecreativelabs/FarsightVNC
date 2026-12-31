import Foundation
import Testing
@testable import FarsightRFB

@Suite struct HandshakeTests {
    @Test func noneSecurityHandshake() async throws {
        let script = ServerScript.greeting(width: 800, height: 600, name: "office-mac")
        let transport = ScriptedTransport(script.bytes)
        let client = RFBClient(transport: transport)
        let info = try await client.start()
        #expect(info.name == "office-mac")
        #expect(info.width == 800 && info.height == 600)
        #expect(info.securityType == .none)
        let out = await transport.outbound
        #expect(Array(out.prefix(12)) == Array("RFB 003.008\n".utf8))
        #expect(out[12] == 1)  // chose None
        #expect(out[13] == 1)  // shared
        #expect(out[14] == 0)  // SetPixelFormat follows
    }

    @Test func appleVersionNegotiatesDown() async throws {
        var s = ServerScript.greeting(width: 10, height: 10)
        s.bytes.replaceSubrange(0..<12, with: Array("RFB 003.889\n".utf8))
        let transport = ScriptedTransport(s.bytes)
        let info = try await RFBClient(transport: transport).start()
        #expect(info.isAppleServer)
        #expect(info.protocolVersion == "3.8")
    }

    @Test func serverRefusalReason() async throws {
        var s = ServerScript()
        s.text("RFB 003.008\n"); s.u8(0); s.u32(9); s.text("Too many!")
        await #expect(throws: RFBError.serverRefused("Too many!")) {
            try await RFBClient(transport: ScriptedTransport(s.bytes)).start()
        }
    }

    @Test func authenticationFailureReason() async throws {
        var s = ServerScript()
        s.text("RFB 003.008\n"); s.u8(1); s.u8(2)
        s.raw([UInt8](repeating: 7, count: 16))  // challenge
        s.u32(1); s.u32(14); s.text("Wrong password")
        await #expect(throws: RFBError.authenticationFailed("Wrong password")) {
            try await RFBClient(transport: ScriptedTransport(s.bytes), credentials: .init(password: "nope")).start()
        }
    }

    @Test func securitySelection() throws {
        let both: [UInt8] = [30, 2, 1]
        #expect(try RFBClient.chooseSecurity(offered: both, credentials: .init(username: "me", password: "pw")) == .appleRemoteDesktop)
        #expect(try RFBClient.chooseSecurity(offered: both, credentials: .init(password: "pw")) == .vncAuthentication)
        #expect(try RFBClient.chooseSecurity(offered: both, credentials: .none) == .none)
        #expect(throws: RFBError.credentialsRequired(needsUsername: true)) {
            try RFBClient.chooseSecurity(offered: [30, 35], credentials: .none)
        }
        #expect(throws: RFBError.credentialsRequired(needsUsername: false)) {
            try RFBClient.chooseSecurity(offered: [2, 1], credentials: .none, allowed: [.vncAuthentication])
        }
        #expect(throws: RFBError.noSupportedSecurityType([19])) {
            try RFBClient.chooseSecurity(offered: [19], credentials: .none)
        }
    }

    /// A macOS account password must never be sent through weak VNC authentication.
    @Test func accountPasswordNeverDowngradedToVNCAuth() {
        #expect(throws: RFBError.self) {
            try RFBClient.chooseSecurity(offered: [2], credentials: .init(username: "me", password: "pw"))
        }
    }

    /// A computer pinned to Mac login refuses a server that suddenly offers no authentication.
    @Test func pinnedSecurityRejectsDowngradeToNone() {
        #expect(throws: RFBError.self) {
            try RFBClient.chooseSecurity(offered: [1], credentials: .init(username: "me", password: "pw"),
                                         allowed: [.appleRemoteDesktop])
        }
    }

    /// RFB 3.3 servers choose the type themselves; a disallowed choice must still be refused.
    @Test func rfb33ServerChosenTypeIsChecked() async {
        var s = ServerScript()
        s.text("RFB 003.003\n"); s.u32(1) // server dictates None
        var cfg = RFBConfiguration(); cfg.allowedSecurityTypes = [.vncAuthentication]
        await #expect(throws: RFBError.self) {
            try await RFBClient(transport: ScriptedTransport(s.bytes), configuration: cfg,
                                credentials: .init(password: "pw")).start()
        }
    }

    /// A server that accepts TCP and then says nothing must not hang the handshake forever.
    @Test func silentServerTimesOut() async {
        var cfg = RFBConfiguration(); cfg.handshakeTimeout = 1
        let started = Date()
        await #expect(throws: RFBError.connectionFailed("The server accepted the connection but did not respond")) {
            try await RFBClient(transport: ScriptedTransport([], holdOpen: true), configuration: cfg).start()
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }

    /// Hostile Diffie-Hellman parameters (even or tiny modulus, degenerate keys) are rejected
    /// with an error rather than a crash.
    @Test func hostileARDParametersAreRejected() {
        let p64 = [UInt8](repeating: 0xFF, count: 64)
        var even = p64; even[63] = 0xFE
        let cases: [(g: [UInt8], p: [UInt8], y: [UInt8])] = [
            ([0, 2], [0x04], [0x01]),                                         // tiny + even (used to trap)
            ([0, 2], even, [UInt8](repeating: 0x11, count: 64)),             // even modulus
            ([0, 1], p64, [UInt8](repeating: 0x11, count: 64)),              // generator 1
            ([0, 2], p64, [UInt8](repeating: 0, count: 63) + [1]),           // server key 1
            ([0, 2], p64, [0xFF] + [UInt8](repeating: 0xFF, count: 62) + [0xFE]), // server key p-1
        ]
        for c in cases {
            #expect(throws: RFBError.self) {
                _ = try RFBCrypto.ardResponse(generator: c.g, prime: c.p, serverPublicKey: c.y, username: "u", password: "p")
            }
        }
    }

    @Test func encodingsAdvertised() async throws {
        let transport = ScriptedTransport(ServerScript.greeting(width: 4, height: 4).bytes)
        var cfg = RFBConfiguration()
        cfg.jpegQuality = 5
        try await RFBClient(transport: transport, configuration: cfg).start()
        let out = await transport.outbound
        // version(12) + security(1) + shared(1) + SetPixelFormat(20) → SetEncodings at 34
        #expect(out[34] == 2)
        let count = Int(out[36]) << 8 | Int(out[37])
        let encs = (0..<count).map { i -> Int32 in
            let o = 38 + i * 4
            return Int32(bitPattern: UInt32(out[o]) << 24 | UInt32(out[o + 1]) << 16 | UInt32(out[o + 2]) << 8 | UInt32(out[o + 3]))
        }
        #expect(encs.first == RFBEncoding.copyRect.rawValue)
        #expect(encs.contains(RFBEncoding.jpegQuality(5).rawValue))
        #expect(encs.contains(RFBEncoding.extendedDesktopSize.rawValue))
    }
}

@Suite struct CryptoTests {
    @Test func desKnownAnswer() throws {
        // FIPS 46 classic test vector.
        let key: [UInt8] = [0x13, 0x34, 0x57, 0x79, 0x9B, 0xBC, 0xDF, 0xF1]
        let plain: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
        #expect(try RFBCrypto.ecb(algorithm: .des, key: key, input: plain) == [0x85, 0xE8, 0x13, 0x54, 0x0F, 0x0A, 0xB4, 0x05])
    }

    @Test func bitReversal() {
        #expect(RFBCrypto.reverseBits(0b0000_0001) == 0b1000_0000)
        #expect(RFBCrypto.reverseBits(0b1100_1010) == 0b0101_0011)
    }

    @Test func vncResponseUsesReversedKey() throws {
        let challenge = [UInt8](0..<16)
        let response = try RFBCrypto.vncResponse(challenge: challenge, password: "secret")
        var key = [UInt8](repeating: 0, count: 8)
        for (i, b) in Array("secret".utf8).enumerated() { key[i] = RFBCrypto.reverseBits(b) }
        #expect(try RFBCrypto.ecbDecrypt(algorithm: .des, key: key, input: response) == challenge)
    }

    @Test func modularExponentiationMatchesNaive() throws {
        func naive(_ b: UInt64, _ e: UInt64, _ m: UInt64) -> UInt64 {
            var r: UInt64 = 1, base = b % m, e = e
            while e > 0 {
                if e & 1 == 1 { r = r * base % m }
                base = base * base % m
                e >>= 1
            }
            return r
        }
        #expect(try BigUInt(4).power(BigUInt(13), modulus: BigUInt(497)) == BigUInt(445))
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let m = UInt64.random(in: 3...UInt64(UInt32.max), using: &rng) | 1
            let b = UInt64.random(in: 0...UInt64(UInt32.max), using: &rng)
            let e = UInt64.random(in: 0...UInt64.max, using: &rng)
            #expect(try BigUInt(b).power(BigUInt(e), modulus: BigUInt(m)) == BigUInt(naive(b, e, m)))
        }
    }

    @Test func bigUIntByteRoundTrip() {
        let bytes: [UInt8] = [0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
        #expect(BigUInt(bytes: bytes).bytes(length: 9) == bytes)
    }

    /// Plays the server side of Apple Remote Desktop auth with the 1024-bit MODP prime.
    @Test func ardRoundTrip() throws {
        let primeHex = "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE65381FFFFFFFFFFFFFFFF"
        let prime = stride(from: 0, to: primeHex.count, by: 2).map { i -> UInt8 in
            let s = primeHex.index(primeHex.startIndex, offsetBy: i)
            return UInt8(primeHex[s...primeHex.index(after: s)], radix: 16)!
        }
        let g = BigUInt(2), p = BigUInt(bytes: prime)
        let serverPriv = BigUInt(bytes: RFBCrypto.randomBytes(128))
        let serverPub = try g.power(serverPriv, modulus: p).bytes(length: 128)

        let (cipher, clientPub) = try RFBCrypto.ardResponse(generator: [0, 2], prime: prime, serverPublicKey: serverPub,
                                                            username: "alice", password: "hunter2")
        #expect(cipher.count == 128 && clientPub.count == 128)

        let shared = try BigUInt(bytes: clientPub).power(serverPriv, modulus: p).bytes(length: 128)
        let plain = try RFBCrypto.ecbDecrypt(algorithm: .aes128, key: RFBCrypto.md5(shared), input: cipher)
        #expect(String(decoding: plain[0..<plain[0..<64].firstIndex(of: 0)!], as: UTF8.self) == "alice")
        #expect(String(decoding: plain[64..<plain[64..<128].firstIndex(of: 0)!], as: UTF8.self) == "hunter2")
    }
}
