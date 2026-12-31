// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct RFBCredentials: Sendable, Equatable {
    public var username: String?
    public var password: String?
    public init(username: String? = nil, password: String? = nil) {
        self.username = username
        self.password = password
    }
    public static let none = RFBCredentials()
}

public struct RFBConfiguration: Sendable, Equatable {
    /// Ask the server to leave other viewers connected (RFB ClientInit shared-flag).
    public var shared: Bool = true
    /// Drop all keyboard, pointer and clipboard input (observe mode).
    public var viewOnly: Bool = false
    /// Preferred rectangle encodings, most preferred first.
    public var encodings: [RFBEncoding] = RFBEncoding.defaultPreference
    /// Tight JPEG quality 0–9, or nil to request lossless only.
    public var jpegQuality: Int? = 8
    /// zlib compression level 0–9.
    public var compressionLevel: Int? = 6
    /// Render the cursor locally from server-supplied shapes (lower latency).
    public var localCursor: Bool = true
    /// Allow security type None when the server offers it.
    public var allowUnauthenticated: Bool = true

    public init() {}
}

public struct RFBServerInfo: Sendable, Equatable {
    public var name: String
    public var width: Int
    public var height: Int
    public var protocolVersion: String
    public var securityType: SecurityType
    public var serverPixelFormat: PixelFormat
    /// The server advertised an Apple ("RFB 003.889") protocol version.
    public var isAppleServer: Bool
}

public enum SecurityType: UInt8, Sendable, CaseIterable {
    case none = 1
    case vncAuthentication = 2
    case appleRemoteDesktop = 30
}

public enum RFBEvent: Sendable {
    case framebufferUpdated(Framebuffer, dirty: RFBRect)
    case framebufferResized(width: Int, height: Int)
    case cursorChanged(RemoteCursor)
    case screensChanged([RemoteScreen])
    case desktopNameChanged(String)
    case bell
    case clipboard(String)
    case disconnected(RFBError?)
}

public struct RFBStatistics: Sendable, Equatable {
    public var bytesReceived: Int = 0
    public var framebufferUpdates: Int = 0
    public var rectangles: [RFBEncoding: Int] = [:]
    public init() {}
}

/// An RFB 3.3 / 3.7 / 3.8 client (RFC 6143) with Apple Remote Desktop authentication,
/// Tight/ZRLE/Hextile/RRE/Zlib/CopyRect/Raw decoding, the cursor, desktop-size,
/// extended-desktop-size and extended-clipboard extensions.
public actor RFBClient {
    public nonisolated let events: AsyncStream<RFBEvent>
    private let continuation: AsyncStream<RFBEvent>.Continuation
    private let transport: RFBTransport
    private let stream: ByteStream
    private var configuration: RFBConfiguration
    private let credentials: RFBCredentials

    private var decoder = RectDecoder(width: 0, height: 0)
    private var serverInfo: RFBServerInfo?
    private var receiveTask: Task<Void, Never>?
    private var supportsExtendedDesktopSize = false
    private var screens: [RemoteScreen] = []
    private var extendedClipboard = false
    private var localClipboard: String?
    private var buttonMask: UInt8 = 0
    private var stats = RFBStatistics()
    private var closed = false

    public init(transport: RFBTransport, configuration: RFBConfiguration = .init(), credentials: RFBCredentials = .none) {
        self.transport = transport
        self.stream = ByteStream(transport: transport)
        self.configuration = configuration
        self.credentials = credentials
        (events, continuation) = AsyncStream.makeStream(of: RFBEvent.self, bufferingPolicy: .bufferingNewest(64))
    }

    // MARK: - Lifecycle

    /// Performs the handshake and starts the receive loop.
    @discardableResult
    public func start() async throws -> RFBServerInfo {
        do {
            let info = try await handshake()
            serverInfo = info
            decoder = RectDecoder(width: info.width, height: info.height)
            try await sendPixelFormat(.bgrx32)
            try await sendEncodings()
            try await requestUpdate(incremental: false)
            receiveTask = Task { await self.receiveLoop() }
            return info
        } catch {
            await transport.close()
            throw error
        }
    }

    public func disconnect() async {
        guard !closed else { return }
        closed = true
        receiveTask?.cancel()
        await transport.close()
        continuation.yield(.disconnected(nil))
        continuation.finish()
    }

    public var info: RFBServerInfo? { serverInfo }
    public var statistics: RFBStatistics {
        var s = stats
        s.bytesReceived = stream.bytesRead
        return s
    }
    public var currentScreens: [RemoteScreen] { screens }
    public var canResizeDesktop: Bool { supportsExtendedDesktopSize }

    // MARK: - Handshake

    private func handshake() async throws -> RFBServerInfo {
        let versionBytes = try await stream.read(12)
        let version = String(decoding: versionBytes, as: UTF8.self)
        guard version.hasPrefix("RFB "), version.hasSuffix("\n") else {
            throw RFBError.unsupportedVersion(version.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let parts = version.dropFirst(4).dropLast().split(separator: ".")
        guard parts.count == 2, let major = Int(parts[0]), let minor = Int(parts[1]), major == 3, minor >= 3 else {
            throw RFBError.unsupportedVersion(version.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let isApple = minor == 889
        let negotiatedMinor = minor >= 8 ? 8 : (minor >= 7 ? 7 : 3)
        try await transport.send(Data("RFB 003.00\(negotiatedMinor)\n".utf8))

        let security = try await negotiateSecurity(minor: negotiatedMinor)

        try await transport.send(Data([configuration.shared ? 1 : 0]))
        let width = Int(try await stream.u16()), height = Int(try await stream.u16())
        let format = PixelFormat.decode(try await stream.read(16))
        let nameLength = Int(try await stream.u32())
        let name = try await stream.string(length: min(nameLength, 1 << 16))
        if nameLength > 1 << 16 { try await stream.skip(nameLength - (1 << 16)) }
        return RFBServerInfo(name: name, width: width, height: height,
                             protocolVersion: "3.\(negotiatedMinor)", securityType: security,
                             serverPixelFormat: format, isAppleServer: isApple)
    }

    private func readReason() async throws -> String {
        let len = Int(try await stream.u32())
        return try await stream.string(length: min(len, 4096))
    }

    private func negotiateSecurity(minor: Int) async throws -> SecurityType {
        let chosen: SecurityType
        if minor == 3 {
            let t = try await stream.u32()
            if t == 0 { throw RFBError.serverRefused(try await readReason()) }
            guard t <= 255, let type = SecurityType(rawValue: UInt8(t)) else {
                throw RFBError.noSupportedSecurityType([UInt8(truncatingIfNeeded: t)])
            }
            chosen = type
        } else {
            let count = Int(try await stream.u8())
            if count == 0 { throw RFBError.serverRefused(try await readReason()) }
            let offered = try await stream.read(count)
            chosen = try Self.chooseSecurity(offered: offered, credentials: credentials,
                                             allowNone: configuration.allowUnauthenticated)
            try await transport.send(Data([chosen.rawValue]))
        }

        switch chosen {
        case .none:
            if minor < 8 { return chosen }
        case .vncAuthentication:
            guard let password = credentials.password else { throw RFBError.credentialsRequired(needsUsername: false) }
            let challenge = try await stream.read(16)
            try await transport.send(Data(try RFBCrypto.vncResponse(challenge: challenge, password: password)))
        case .appleRemoteDesktop:
            guard let user = credentials.username, let password = credentials.password else {
                throw RFBError.credentialsRequired(needsUsername: true)
            }
            let generator = try await stream.read(2)
            let keyLength = Int(try await stream.u16())
            guard keyLength > 0, keyLength <= 1024 else { throw RFBError.protocolViolation("Bad ARD key length") }
            let prime = try await stream.read(keyLength)
            let serverKey = try await stream.read(keyLength)
            let response = try RFBCrypto.ardResponse(generator: generator, prime: prime, serverPublicKey: serverKey,
                                                     username: user, password: password)
            try await transport.send(Data(response.ciphertext + response.publicKey))
        }

        let result = try await stream.u32()
        if result != 0 {
            let reason = minor >= 8 ? try await readReason() : "Incorrect credentials"
            throw RFBError.authenticationFailed(reason.isEmpty ? "Incorrect credentials" : reason)
        }
        return chosen
    }

    /// Picks the best security type the server offers for the credentials we hold.
    static func chooseSecurity(offered: [UInt8], credentials: RFBCredentials, allowNone: Bool) throws -> SecurityType {
        let types = Set(offered.compactMap(SecurityType.init(rawValue:)))
        let hasUser = !(credentials.username ?? "").isEmpty
        let hasPassword = credentials.password != nil
        if hasUser && hasPassword && types.contains(.appleRemoteDesktop) { return .appleRemoteDesktop }
        if hasPassword && types.contains(.vncAuthentication) { return .vncAuthentication }
        if allowNone && types.contains(.none) { return .none }
        if types.contains(.vncAuthentication) { throw RFBError.credentialsRequired(needsUsername: false) }
        if types.contains(.appleRemoteDesktop) { throw RFBError.credentialsRequired(needsUsername: true) }
        throw RFBError.noSupportedSecurityType(offered)
    }

    // MARK: - Client → server messages

    private func send(_ w: ByteWriter) async throws { try await transport.send(w.data) }

    private func sendPixelFormat(_ f: PixelFormat) async throws {
        var w = ByteWriter()
        w.u8(0); w.padding(3)
        f.encode(into: &w)
        try await send(w)
    }

    private func sendEncodings() async throws {
        var list = configuration.encodings
        if configuration.localCursor { list.append(.cursor) }
        list += [.desktopSize, .extendedDesktopSize, .lastRect, .desktopName, .extendedClipboard]
        if let q = configuration.jpegQuality { list.append(.jpegQuality(q)) }
        if let c = configuration.compressionLevel { list.append(.compressionLevel(c)) }
        var w = ByteWriter()
        w.u8(2); w.padding(1); w.u16(UInt16(list.count))
        for e in list { w.s32(e.rawValue) }
        try await send(w)
    }

    /// Changes encodings / image quality mid-session (e.g. adaptive quality on a slow link).
    public func update(configuration newValue: RFBConfiguration) async throws {
        let encodingsChanged = newValue.encodings != configuration.encodings
            || newValue.jpegQuality != configuration.jpegQuality
            || newValue.compressionLevel != configuration.compressionLevel
            || newValue.localCursor != configuration.localCursor
        configuration = newValue
        if encodingsChanged { try await sendEncodings() }
    }

    public func requestUpdate(incremental: Bool, region: RFBRect? = nil) async throws {
        let r = region ?? decoder.framebuffer.bounds
        var w = ByteWriter()
        w.u8(3); w.u8(incremental ? 1 : 0)
        w.u16(UInt16(clamping: r.x)); w.u16(UInt16(clamping: r.y))
        w.u16(UInt16(clamping: r.width)); w.u16(UInt16(clamping: r.height))
        try await send(w)
    }

    public func sendKey(_ keysym: UInt32, down: Bool) async {
        guard !configuration.viewOnly, !closed else { return }
        var w = ByteWriter()
        w.u8(4); w.u8(down ? 1 : 0); w.padding(2); w.u32(keysym)
        try? await send(w)
    }

    /// Presses and releases a key, optionally holding modifiers (e.g. ⌘⇥).
    public func tapKey(_ keysym: UInt32, modifiers: [UInt32] = []) async {
        for m in modifiers { await sendKey(m, down: true) }
        await sendKey(keysym, down: true)
        await sendKey(keysym, down: false)
        for m in modifiers.reversed() { await sendKey(m, down: false) }
    }

    /// Types a string as a sequence of key presses.
    public func type(_ text: String) async {
        for scalar in text.unicodeScalars { await tapKey(KeySym.forScalar(scalar)) }
    }

    /// Pointer buttons: bit 0 left, 1 middle, 2 right, 3/4 wheel up/down, 5/6 wheel left/right.
    public func sendPointer(x: Int, y: Int, buttons: UInt8) async {
        guard !configuration.viewOnly, !closed else { return }
        buttonMask = buttons
        var w = ByteWriter()
        w.u8(5); w.u8(buttons)
        w.u16(UInt16(clamping: max(0, x))); w.u16(UInt16(clamping: max(0, y)))
        try? await send(w)
    }

    public enum ScrollDirection: Sendable { case up, down, left, right }

    public func scroll(_ direction: ScrollDirection, x: Int, y: Int, steps: Int = 1) async {
        let bit: UInt8
        switch direction {
        case .up: bit = 1 << 3
        case .down: bit = 1 << 4
        case .left: bit = 1 << 5
        case .right: bit = 1 << 6
        }
        let base = buttonMask & 0b111
        for _ in 0..<max(1, steps) {
            await sendPointer(x: x, y: y, buttons: base | bit)
            await sendPointer(x: x, y: y, buttons: base)
        }
    }

    /// Sends text to the remote clipboard (UTF-8 via Extended Clipboard when available, else Latin-1).
    public func sendClipboard(_ text: String) async {
        guard !configuration.viewOnly, !closed else { return }
        localClipboard = text
        if extendedClipboard {
            try? await sendExtendedClipboard(flags: ExtClip.notify | ExtClip.text, payload: [])
        } else {
            let latin1 = Array(text.unicodeScalars.map { $0.value <= 0xFF ? UInt8($0.value) : UInt8(ascii: "?") })
            var w = ByteWriter()
            w.u8(6); w.padding(3); w.u32(UInt32(latin1.count)); w.append(latin1)
            try? await send(w)
        }
    }

    /// Asks the server to resize the remote desktop (ExtendedDesktopSize / SetDesktopSize).
    /// Returns false if the server does not support remote resizing.
    @discardableResult
    public func requestDesktopSize(width: Int, height: Int) async -> Bool {
        guard supportsExtendedDesktopSize, !closed, width > 0, height > 0 else { return false }
        var layout = screens
        if layout.isEmpty { layout = [RemoteScreen(id: 0, frame: RFBRect(x: 0, y: 0, width: width, height: height), flags: 0)] }
        if layout.count == 1 { layout[0].frame = RFBRect(x: 0, y: 0, width: width, height: height) }
        var w = ByteWriter()
        w.u8(251); w.padding(1); w.u16(UInt16(clamping: width)); w.u16(UInt16(clamping: height))
        w.u8(UInt8(clamping: layout.count)); w.padding(1)
        for s in layout {
            w.u32(s.id)
            w.u16(UInt16(clamping: s.frame.x)); w.u16(UInt16(clamping: s.frame.y))
            w.u16(UInt16(clamping: s.frame.width)); w.u16(UInt16(clamping: s.frame.height))
            w.u32(s.flags)
        }
        return (try? await send(w)) != nil
    }

    // MARK: - Receive loop

    private func receiveLoop() async {
        do {
            while !Task.isCancelled {
                let type = try await stream.u8()
                switch type {
                case 0: try await handleFramebufferUpdate()
                case 1: // SetColourMapEntries — irrelevant for true colour, skip.
                    try await stream.skip(1)
                    _ = try await stream.u16()
                    let n = Int(try await stream.u16())
                    try await stream.skip(n * 6)
                case 2: continuation.yield(.bell)
                case 3: try await handleServerCutText()
                default: throw RFBError.protocolViolation("Unknown server message \(type)")
                }
            }
        } catch {
            guard !closed else { return }
            closed = true
            await transport.close()
            continuation.yield(.disconnected(error as? RFBError ?? .connectionFailed(error.localizedDescription)))
            continuation.finish()
        }
    }

    private func handleFramebufferUpdate() async throws {
        try await stream.skip(1)
        let count = Int(try await stream.u16())
        var dirty = RFBRect(x: 0, y: 0, width: 0, height: 0)
        var i = 0
        while count == 0xFFFF || i < count {
            i += 1
            let b = try await stream.read(12)
            let rect = RFBRect(x: Int(UInt16(b[0]) << 8 | UInt16(b[1])), y: Int(UInt16(b[2]) << 8 | UInt16(b[3])),
                               width: Int(UInt16(b[4]) << 8 | UInt16(b[5])), height: Int(UInt16(b[6]) << 8 | UInt16(b[7])))
            let enc = RFBEncoding(rawValue: Int32(bitPattern: UInt32(b[8]) << 24 | UInt32(b[9]) << 16 | UInt32(b[10]) << 8 | UInt32(b[11])))
            stats.rectangles[enc, default: 0] += 1
            switch enc {
            case .lastRect:
                i = count == 0xFFFF ? Int.max : count
            case .cursor:
                let cursor = try await decoder.decodeCursor(rect, stream)
                continuation.yield(.cursorChanged(cursor))
            case .desktopSize:
                resize(width: rect.width, height: rect.height)
                dirty = decoder.framebuffer.bounds
            case .extendedDesktopSize:
                let n = Int(try await stream.u8())
                try await stream.skip(3)
                var list = [RemoteScreen]()
                for _ in 0..<n {
                    let s = try await stream.read(16)
                    func u16(_ o: Int) -> Int { Int(UInt16(s[o]) << 8 | UInt16(s[o + 1])) }
                    let id = UInt32(s[0]) << 24 | UInt32(s[1]) << 16 | UInt32(s[2]) << 8 | UInt32(s[3])
                    let flags = UInt32(s[12]) << 24 | UInt32(s[13]) << 16 | UInt32(s[14]) << 8 | UInt32(s[15])
                    list.append(RemoteScreen(id: id, frame: RFBRect(x: u16(4), y: u16(6), width: u16(8), height: u16(10)), flags: flags))
                }
                supportsExtendedDesktopSize = true
                let status = rect.y
                if status == 0 {
                    resize(width: rect.width, height: rect.height)
                    screens = list
                    continuation.yield(.screensChanged(list))
                    dirty = decoder.framebuffer.bounds
                }
            case .desktopName:
                let len = Int(try await stream.u32())
                let name = try await stream.string(length: len)
                serverInfo?.name = name
                continuation.yield(.desktopNameChanged(name))
            default:
                try await decoder.decode(enc, rect: rect, from: stream)
                dirty = dirty.union(rect)
            }
        }
        stats.framebufferUpdates += 1
        if !dirty.isEmpty { continuation.yield(.framebufferUpdated(decoder.framebuffer, dirty: dirty)) }
        try await requestUpdate(incremental: true)
    }

    private func resize(width: Int, height: Int) {
        guard width != decoder.framebuffer.width || height != decoder.framebuffer.height else { return }
        decoder.framebuffer.resize(width: width, height: height)
        serverInfo?.width = width
        serverInfo?.height = height
        continuation.yield(.framebufferResized(width: width, height: height))
    }

    // MARK: - Clipboard

    enum ExtClip {
        static let text: UInt32 = 1 << 0
        static let caps: UInt32 = 1 << 24
        static let request: UInt32 = 1 << 25
        static let peek: UInt32 = 1 << 26
        static let notify: UInt32 = 1 << 27
        static let provide: UInt32 = 1 << 28
    }

    private func handleServerCutText() async throws {
        try await stream.skip(3)
        let length = try await stream.s32()
        if length >= 0 {
            let bytes = try await stream.read(Int(length))
            let text = String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
            if !configuration.viewOnly { continuation.yield(.clipboard(text.replacingOccurrences(of: "\r\n", with: "\n"))) }
            return
        }
        let size = Int(-Int64(length))
        guard size >= 4 else { throw RFBError.protocolViolation("Extended clipboard message too short") }
        let flags = try await stream.u32()
        let payload = try await stream.read(size - 4)
        try await handleExtendedClipboard(flags: flags, payload: payload)
    }

    private func handleExtendedClipboard(flags: UInt32, payload: [UInt8]) async throws {
        if flags & ExtClip.caps != 0 {
            extendedClipboard = true
            var w = ByteWriter()
            w.u32(10 * 1024 * 1024) // max text size we accept
            try await sendExtendedClipboard(flags: ExtClip.caps | ExtClip.text | ExtClip.request | ExtClip.peek
                                                | ExtClip.notify | ExtClip.provide, payload: w.bytes)
        } else if flags & ExtClip.request != 0 {
            guard flags & ExtClip.text != 0, let text = localClipboard else { return }
            var body = Array(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)
            body.append(0)
            var w = ByteWriter()
            w.u32(UInt32(body.count)); w.append(body)
            try await sendExtendedClipboard(flags: ExtClip.provide | ExtClip.text, payload: Deflate.compress(w.bytes))
        } else if flags & ExtClip.peek != 0 {
            try await sendExtendedClipboard(flags: ExtClip.notify | (localClipboard == nil ? 0 : ExtClip.text), payload: [])
        } else if flags & ExtClip.notify != 0 {
            if flags & ExtClip.text != 0, !configuration.viewOnly {
                try await sendExtendedClipboard(flags: ExtClip.request | ExtClip.text, payload: [])
            }
        } else if flags & ExtClip.provide != 0 {
            guard flags & ExtClip.text != 0 else { return }
            let data = try Inflater().inflate(payload)
            guard data.count >= 4 else { return }
            let len = Int(UInt32(data[0]) << 24 | UInt32(data[1]) << 16 | UInt32(data[2]) << 8 | UInt32(data[3]))
            var text = data.dropFirst(4).prefix(len)
            if text.last == 0 { text = text.dropLast() }
            continuation.yield(.clipboard(String(decoding: text, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")))
        }
    }

    private func sendExtendedClipboard(flags: UInt32, payload: [UInt8]) async throws {
        var w = ByteWriter()
        w.u8(6); w.padding(3)
        w.s32(-Int32(payload.count + 4))
        w.u32(flags)
        w.append(payload)
        try await send(w)
    }
}
