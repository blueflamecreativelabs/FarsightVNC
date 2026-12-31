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
    /// Fetch the server's clipboard when it announces new text. Off when sharing is off, so
    /// the text isn't transferred at all.
    public var receiveClipboard: Bool = true
    /// Preferred rectangle encodings, most preferred first.
    public var encodings: [RFBEncoding] = RFBEncoding.defaultPreference
    /// Tight JPEG quality 0–9, or nil to request lossless only.
    public var jpegQuality: Int? = 8
    /// zlib compression level 0–9.
    public var compressionLevel: Int? = 6
    /// Render the cursor locally from server-supplied shapes (lower latency).
    public var localCursor: Bool = true
    /// Security types this connection may use. Saved computers pin the method they were set up
    /// with, so a hostile server or man-in-the-middle cannot silently downgrade to no
    /// authentication or to the weak VNC-password scheme.
    public var allowedSecurityTypes: Set<SecurityType> = Set(SecurityType.allCases)
    /// Seconds allowed for TCP-connected → ServerInit. A server that accepts the connection
    /// but never speaks would otherwise hang the session forever.
    public var handshakeTimeout: Double = 20

    public init() {}
}

/// Hard limits on server-controlled sizes. A VNC server is untrusted input: without these a
/// 12-byte header could demand gigabytes of memory.
public enum RFBLimits {
    /// Largest accepted framebuffer edge (16K covers multi-monitor 5K/6K setups).
    public static let maxDimension = 16_384
    /// Largest accepted framebuffer area in pixels (256 MiB at 32 bpp).
    public static let maxPixels = 64 << 20
    /// Largest cursor edge.
    public static let maxCursorDimension = 1_024
    /// Largest clipboard text we accept or send (also advertised to the server).
    public static let maxClipboardBytes = 10 << 20
    /// Desktop names longer than this are truncated.
    public static let maxNameBytes = 4_096

    static func validate(width: Int, height: Int) throws {
        guard width <= maxDimension, height <= maxDimension, width * height <= maxPixels else {
            throw RFBError.protocolViolation("Server desktop \(width)×\(height) exceeds the supported size")
        }
    }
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

    public var displayName: String {
        switch self {
        case .none: return "no authentication"
        case .vncAuthentication: return "VNC password"
        case .appleRemoteDesktop: return "macOS account login"
        }
    }
}

public enum RFBEvent: Sendable {
    /// A new frame is waiting in `RFBClient.frames`. Emitted only when the slot goes from empty
    /// to full, so a slow consumer coalesces updates instead of queueing whole framebuffers.
    case frameReady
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

/// Single-frame mailbox between the receive loop and the UI.
///
/// The producer overwrites the pending frame (unioning dirty rectangles), so memory stays
/// bounded at one extra framebuffer no matter how far the consumer falls behind.
public final class FrameSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: Framebuffer?
    private var dirty = RFBRect(x: 0, y: 0, width: 0, height: 0)

    /// Stores `framebuffer`; returns true when the slot was empty (the consumer needs a nudge).
    func publish(_ framebuffer: Framebuffer, dirty rect: RFBRect) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let wasEmpty = frame == nil
        frame = framebuffer
        dirty = wasEmpty ? rect : dirty.union(rect)
        return wasEmpty
    }

    /// Removes and returns the pending frame. Release it promptly: while a consumer holds
    /// the snapshot, the decoder's next write has to copy the pixel buffer.
    public func take() -> (framebuffer: Framebuffer, dirty: RFBRect)? {
        lock.lock(); defer { lock.unlock() }
        guard let f = frame else { return nil }
        frame = nil
        return (f, dirty)
    }
}

/// Thread-safe boolean used by watchdogs.
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// An RFB 3.3 / 3.7 / 3.8 client (RFC 6143) with Apple Remote Desktop authentication,
/// Tight/ZRLE/Hextile/RRE/Zlib/CopyRect/Raw decoding, the cursor, desktop-size,
/// extended-desktop-size and extended-clipboard extensions.
///
/// Concurrency: `stream` and `decoder` belong exclusively to the handshake and then the
/// receive loop (see `ByteStream`). Other actor methods use the actor-owned mirrors
/// `framebufferBounds` and `bytesReceived` instead, so they never race the decoder.
public actor RFBClient {
    public nonisolated let events: AsyncStream<RFBEvent>
    /// The latest decoded frame; read it when `.frameReady` arrives.
    public nonisolated let frames = FrameSlot()
    private let continuation: AsyncStream<RFBEvent>.Continuation
    private let transport: RFBTransport
    private let stream: ByteStream
    private var configuration: RFBConfiguration
    private let credentials: RFBCredentials

    private var decoder = RectDecoder(width: 0, height: 0)
    private var framebufferBounds = RFBRect(x: 0, y: 0, width: 0, height: 0)
    private var bytesReceived = 0
    private var lastSend: Task<Void, Error>?
    private var pointerX = 0, pointerY = 0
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
        // Control events are small and must never be dropped; frames travel through `frames`.
        (events, continuation) = AsyncStream.makeStream(of: RFBEvent.self, bufferingPolicy: .unbounded)
    }

    // MARK: - Lifecycle

    /// Performs the handshake and starts the receive loop.
    @discardableResult
    public func start() async throws -> RFBServerInfo {
        let timedOut = LockedFlag()
        let watchdog = Task { [transport, timeout = configuration.handshakeTimeout] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, timeout) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            timedOut.set()
            await transport.close()
        }
        defer { watchdog.cancel() }
        do {
            let info = try await handshake()
            watchdog.cancel()
            serverInfo = info
            decoder = RectDecoder(width: info.width, height: info.height)
            framebufferBounds = RFBRect(x: 0, y: 0, width: info.width, height: info.height)
            bytesReceived = stream.bytesRead
            try await sendPixelFormat(.bgrx32)
            try await sendEncodings()
            try await requestUpdate(incremental: false)
            receiveTask = Task { [weak self] in await self?.receiveLoop() }
            return info
        } catch {
            await transport.close()
            if timedOut.isSet {
                throw RFBError.connectionFailed("The server accepted the connection but did not respond")
            }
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
        s.bytesReceived = bytesReceived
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
        try RFBLimits.validate(width: width, height: height)
        let format = PixelFormat.decode(try await stream.read(16))
        let name = try await readName()
        return RFBServerInfo(name: name, width: width, height: height,
                             protocolVersion: "3.\(negotiatedMinor)", securityType: security,
                             serverPixelFormat: format, isAppleServer: isApple)
    }

    /// Reads a u32-length-prefixed name, keeping at most `maxNameBytes`.
    private func readName() async throws -> String {
        let length = Int(try await stream.u32())
        let name = try await stream.string(length: min(length, RFBLimits.maxNameBytes))
        if length > RFBLimits.maxNameBytes { try await stream.skip(length - RFBLimits.maxNameBytes) }
        return name
    }

    private func readReason() async throws -> String {
        let len = Int(try await stream.u32())
        let reason = try await stream.string(length: min(len, 4096))
        if len > 4096 { try await stream.skip(len - 4096) }
        return reason
    }

    private func negotiateSecurity(minor: Int) async throws -> SecurityType {
        let chosen: SecurityType
        if minor == 3 {
            let t = try await stream.u32()
            if t == 0 { throw RFBError.serverRefused(try await readReason()) }
            guard t <= 255, let type = SecurityType(rawValue: UInt8(t)) else {
                throw RFBError.noSupportedSecurityType([UInt8(truncatingIfNeeded: t)])
            }
            // RFB 3.3 servers dictate the type; still refuse one this computer doesn't allow.
            chosen = try Self.chooseSecurity(offered: [type.rawValue], credentials: credentials,
                                             allowed: configuration.allowedSecurityTypes)
        } else {
            let count = Int(try await stream.u8())
            if count == 0 { throw RFBError.serverRefused(try await readReason()) }
            let offered = try await stream.read(count)
            chosen = try Self.chooseSecurity(offered: offered, credentials: credentials,
                                             allowed: configuration.allowedSecurityTypes)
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
            guard keyLength >= RFBCrypto.minimumARDKeyLength, keyLength <= 1024 else {
                throw RFBError.authenticationFailed("Server sent unsafe key-exchange parameters (key length \(keyLength))")
            }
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
    ///
    /// Account credentials (username + password) are only ever sent through Apple Remote
    /// Desktop authentication: VNC authentication would expose the first 8 characters of the
    /// account password to an offline attack on a challenge the server chose.
    static func chooseSecurity(offered: [UInt8], credentials: RFBCredentials,
                               allowed: Set<SecurityType> = Set(SecurityType.allCases)) throws -> SecurityType {
        let known = Set(offered.compactMap(SecurityType.init(rawValue:)))
        let types = known.intersection(allowed)
        let hasUser = !(credentials.username ?? "").isEmpty
        let hasPassword = credentials.password != nil
        if hasUser && hasPassword && types.contains(.appleRemoteDesktop) { return .appleRemoteDesktop }
        if hasPassword && !hasUser && types.contains(.vncAuthentication) { return .vncAuthentication }
        if types.contains(.none) { return .none }
        if hasUser && hasPassword && types.contains(.vncAuthentication) {
            throw RFBError.insecureAuthentication(
                "This computer only accepts a VNC password. Your account password was not sent; set the computer's authentication to “VNC Password” to continue.")
        }
        if types.contains(.appleRemoteDesktop) { throw RFBError.credentialsRequired(needsUsername: true) }
        if types.contains(.vncAuthentication) { throw RFBError.credentialsRequired(needsUsername: false) }
        if !known.isEmpty {
            let names = known.map(\.displayName).sorted().joined(separator: ", ")
            throw RFBError.insecureAuthentication(
                "The server offered only \(names), which this computer is not set up to use. Connection stopped in case someone is impersonating it.")
        }
        throw RFBError.noSupportedSecurityType(offered)
    }

    // MARK: - Client → server messages

    /// Sends in strict call order. `transport.send` runs off the actor, so two reentrant callers
    /// could otherwise reach the socket out of order (e.g. a key-up before its key-down).
    private func send(_ w: ByteWriter) async throws {
        let previous = lastSend
        let data = w.data
        let task = Task { [transport] in
            _ = await previous?.result
            try await transport.send(data)
        }
        lastSend = task
        try await task.value
    }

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
        let r = region ?? framebufferBounds
        var w = ByteWriter()
        w.u8(3); w.u8(incremental ? 1 : 0)
        w.u16(UInt16(clamping: r.x)); w.u16(UInt16(clamping: r.y))
        w.u16(UInt16(clamping: r.width)); w.u16(UInt16(clamping: r.height))
        try await send(w)
    }

    private static func key(_ w: inout ByteWriter, _ keysym: UInt32, down: Bool) {
        w.u8(4); w.u8(down ? 1 : 0); w.padding(2); w.u32(keysym)
    }

    private static func pointer(_ w: inout ByteWriter, x: Int, y: Int, buttons: UInt8) {
        w.u8(5); w.u8(buttons)
        w.u16(UInt16(clamping: max(0, x))); w.u16(UInt16(clamping: max(0, y)))
    }

    private var acceptsInput: Bool { !configuration.viewOnly && !closed }

    public func sendKey(_ keysym: UInt32, down: Bool) async {
        guard acceptsInput else { return }
        var w = ByteWriter()
        Self.key(&w, keysym, down: down)
        try? await send(w)
    }

    /// Presses and releases a key, optionally holding modifiers (e.g. ⌘⇥), as one write so
    /// no other input can land in the middle of the chord.
    public func tapKey(_ keysym: UInt32, modifiers: [UInt32] = []) async {
        guard acceptsInput else { return }
        var w = ByteWriter(capacity: 8 * (2 + modifiers.count * 2))
        for m in modifiers { Self.key(&w, m, down: true) }
        Self.key(&w, keysym, down: true)
        Self.key(&w, keysym, down: false)
        for m in modifiers.reversed() { Self.key(&w, m, down: false) }
        try? await send(w)
    }

    /// Types a string as key presses, sent as a single write.
    public func type(_ text: String) async {
        guard acceptsInput, !text.isEmpty else { return }
        var w = ByteWriter(capacity: text.unicodeScalars.count * 16)
        for scalar in text.unicodeScalars {
            let k = KeySym.forScalar(scalar)
            Self.key(&w, k, down: true)
            Self.key(&w, k, down: false)
        }
        try? await send(w)
    }

    /// Pointer buttons: bit 0 left, 1 middle, 2 right, 3/4 wheel up/down, 5/6 wheel left/right.
    public func sendPointer(x: Int, y: Int, buttons: UInt8) async {
        guard acceptsInput else { return }
        buttonMask = buttons & 0b111
        pointerX = x; pointerY = y
        var w = ByteWriter()
        Self.pointer(&w, x: x, y: y, buttons: buttons)
        try? await send(w)
    }

    public enum ScrollDirection: Sendable { case up, down, left, right }

    /// Sends wheel clicks as one write, preserving whichever buttons are held *now*.
    public func scroll(_ direction: ScrollDirection, x: Int, y: Int, steps: Int = 1) async {
        guard acceptsInput else { return }
        let bit: UInt8
        switch direction {
        case .up: bit = 1 << 3
        case .down: bit = 1 << 4
        case .left: bit = 1 << 5
        case .right: bit = 1 << 6
        }
        let n = min(max(1, steps), 64)
        let base = buttonMask
        pointerX = x; pointerY = y
        var w = ByteWriter(capacity: n * 12)
        for _ in 0..<n {
            Self.pointer(&w, x: x, y: y, buttons: base | bit)
            Self.pointer(&w, x: x, y: y, buttons: base)
        }
        try? await send(w)
    }

    /// Releases every held button and the given keys, e.g. when the view loses focus.
    public func releaseAll(keys: [UInt32]) async {
        guard acceptsInput else { return }
        var w = ByteWriter()
        for k in keys { Self.key(&w, k, down: false) }
        if buttonMask != 0 {
            buttonMask = 0
            Self.pointer(&w, x: pointerX, y: pointerY, buttons: 0)
        }
        if !w.bytes.isEmpty { try? await send(w) }
    }

    /// Sends text to the remote clipboard (UTF-8 via Extended Clipboard when available, else Latin-1).
    public func sendClipboard(_ text: String) async {
        guard acceptsInput, text.utf8.count <= RFBLimits.maxClipboardBytes else { return }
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
                defer { bytesReceived = stream.bytesRead }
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
        // 0xFFFF means "unknown number of rectangles, terminated by LastRect".
        let openEnded = count == 0xFFFF
        var dirty = RFBRect(x: 0, y: 0, width: 0, height: 0)
        var processed = 0
        rects: while openEnded || processed < count {
            processed += 1
            let b = try await stream.read(12)
            let rect = RFBRect(x: Int(UInt16(b[0]) << 8 | UInt16(b[1])), y: Int(UInt16(b[2]) << 8 | UInt16(b[3])),
                               width: Int(UInt16(b[4]) << 8 | UInt16(b[5])), height: Int(UInt16(b[6]) << 8 | UInt16(b[7])))
            let enc = RFBEncoding(rawValue: Int32(bitPattern: UInt32(b[8]) << 24 | UInt32(b[9]) << 16 | UInt32(b[10]) << 8 | UInt32(b[11])))
            stats.rectangles[enc, default: 0] += 1
            switch enc {
            case .lastRect:
                break rects
            case .cursor:
                guard rect.width <= RFBLimits.maxCursorDimension, rect.height <= RFBLimits.maxCursorDimension else {
                    throw RFBError.protocolViolation("Cursor \(rect.width)×\(rect.height) exceeds limit")
                }
                let cursor = try await decoder.decodeCursor(rect, stream)
                continuation.yield(.cursorChanged(cursor))
            case .desktopSize:
                try resize(width: rect.width, height: rect.height)
                dirty = framebufferBounds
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
                    try resize(width: rect.width, height: rect.height)
                    screens = list
                    continuation.yield(.screensChanged(list))
                    dirty = framebufferBounds
                }
            case .desktopName:
                let name = try await readName()
                serverInfo?.name = name
                continuation.yield(.desktopNameChanged(name))
            default:
                // Encoded rectangles must lie inside the framebuffer; their payload sizes are
                // derived from the rectangle, so this bounds every decoder allocation.
                guard rect.maxX <= framebufferBounds.width, rect.maxY <= framebufferBounds.height else {
                    throw RFBError.protocolViolation(
                        "Rectangle \(rect.width)×\(rect.height)+\(rect.x)+\(rect.y) lies outside the \(framebufferBounds.width)×\(framebufferBounds.height) desktop")
                }
                try await decoder.decode(enc, rect: rect, from: stream)
                dirty = dirty.union(rect)
            }
        }
        stats.framebufferUpdates += 1
        if !dirty.isEmpty, frames.publish(decoder.framebuffer, dirty: dirty) {
            continuation.yield(.frameReady)
        }
        try await requestUpdate(incremental: true)
    }

    private func resize(width: Int, height: Int) throws {
        try RFBLimits.validate(width: width, height: height)
        guard width != framebufferBounds.width || height != framebufferBounds.height else { return }
        decoder.framebuffer.resize(width: width, height: height)
        framebufferBounds = RFBRect(x: 0, y: 0, width: width, height: height)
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
            guard Int(length) <= RFBLimits.maxClipboardBytes else {
                try await stream.skip(Int(length)) // too large: drain and ignore
                return
            }
            let bytes = try await stream.read(Int(length))
            let text = String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
            if !configuration.viewOnly { continuation.yield(.clipboard(text.replacingOccurrences(of: "\r\n", with: "\n"))) }
            return
        }
        let size = Int(-Int64(length))
        guard size >= 4 else { throw RFBError.protocolViolation("Extended clipboard message too short") }
        let flags = try await stream.u32()
        guard size - 4 <= RFBLimits.maxClipboardBytes else {
            try await stream.skip(size - 4)
            return
        }
        let payload = try await stream.read(size - 4)
        try await handleExtendedClipboard(flags: flags, payload: payload)
    }

    private func handleExtendedClipboard(flags: UInt32, payload: [UInt8]) async throws {
        if flags & ExtClip.caps != 0 {
            extendedClipboard = true
            var w = ByteWriter()
            w.u32(UInt32(RFBLimits.maxClipboardBytes)) // max text size we accept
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
            if flags & ExtClip.text != 0, !configuration.viewOnly, configuration.receiveClipboard {
                try await sendExtendedClipboard(flags: ExtClip.request | ExtClip.text, payload: [])
            }
        } else if flags & ExtClip.provide != 0 {
            guard flags & ExtClip.text != 0 else { return }
            let data = try Inflater().inflate(payload, maxOutput: RFBLimits.maxClipboardBytes + 8)
            guard data.count >= 4 else { return }
            let len = Int(UInt32(data[0]) << 24 | UInt32(data[1]) << 16 | UInt32(data[2]) << 8 | UInt32(data[3]))
            var text = data.dropFirst(4).prefix(len)
            if text.last == 0 { text = text.dropLast() }
            guard !configuration.viewOnly else { return }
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
