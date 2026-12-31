// SPDX-License-Identifier: GPL-3.0-or-later
// farsight — command-line companion: discover, probe, screenshot and wake VNC computers.
import Foundation
import FarsightRFB
import FarsightCore
#if canImport(Network)
import Network
#endif
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif

let usage = """
farsight — FarsightVNC command-line tool

USAGE:
  farsight discover [--timeout <seconds>]     List VNC / Screen Sharing computers on the local network
  farsight info <vnc-url>                     Connect and print server details
  farsight screenshot <vnc-url> <out.png> [--wait <seconds>] [--stats] [--encoding <name>] [--lossless]
                                              Save a PNG of the remote screen
  farsight wake <mac-address>                 Send a Wake-on-LAN magic packet
  farsight version

URLs: vnc://[user@]host[:port]  ·  ssh://[user@]sshhost[:port]?vnc-port=5900
Passwords are read from $FARSIGHT_PASSWORD, or prompted for (never pass them on the command line).
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("farsight: \(message)\n".utf8))
    exit(1)
}

func password(for url: ConnectionURL, needed: Bool) -> String? {
    if let p = url.password { return p }
    if let p = ProcessInfo.processInfo.environment["FARSIGHT_PASSWORD"] { return p }
    guard needed else { return nil }
    var buf = [CChar](repeating: 0, count: 256)
    guard let r = readpassphrase("Password: ", &buf, buf.count, 0) else { return nil }
    return String(cString: r)
}

/// `--encoding tight|zrle|hextile|zlib|rre|raw` forces a single rectangle encoding (handy for testing servers).
func configuration() -> RFBConfiguration {
    var c = RFBConfiguration()
    let a = CommandLine.arguments
    if let i = a.firstIndex(of: "--encoding"), i + 1 < a.count {
        let map: [String: RFBEncoding] = ["tight": .tight, "zrle": .zrle, "hextile": .hextile, "zlib": .zlib, "rre": .rre, "raw": .raw]
        guard let e = map[a[i + 1].lowercased()] else { fail("unknown encoding \(a[i + 1])") }
        c.encodings = e == .raw ? [.raw] : [e, .raw]
    }
    if a.contains("--lossless") { c.jpegQuality = nil }
    return c
}

func connect(_ arg: String) async throws -> (RFBClient, RFBServerInfo, SSHTunnel?) {
    guard let url = ConnectionURL.parseQuickConnect(arg) else { fail("invalid URL \(arg)") }
    var tunnel: SSHTunnel?
    let transport: NetworkTransport
    if url.kind == .ssh {
        var o = SSHTunnel.Options(sshHost: url.host, username: url.username ?? "")
        o.sshPort = url.port ?? 22
        o.targetPort = url.vncPort
        let t = SSHTunnel(options: o)
        let port = try await t.start()
        tunnel = t
        transport = NetworkTransport(host: "127.0.0.1", port: port)
    } else {
        transport = NetworkTransport(host: url.host, port: url.port ?? 5900)
    }
    try await transport.open()
    var creds = RFBCredentials(username: url.kind == .ssh ? nil : url.username, password: password(for: url, needed: false))
    do {
        let client = RFBClient(transport: transport, configuration: configuration(), credentials: creds)
        return (client, try await client.start(), tunnel)
    } catch RFBError.credentialsRequired(let needsUser) {
        if needsUser && creds.username == nil {
            print("Username: ", terminator: "")
            creds.username = readLine()
        }
        creds.password = password(for: url, needed: true)
        let retry = url.kind == .ssh ? NetworkTransport(host: "127.0.0.1", port: tunnel!.localPort)
                                     : NetworkTransport(host: url.host, port: url.port ?? 5900)
        try await retry.open()
        let client = RFBClient(transport: retry, configuration: configuration(), credentials: creds)
        return (client, try await client.start(), tunnel)
    }
}

func run() async {
    var args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else { print(usage); exit(0) }
    args.removeFirst()

    do {
        switch command {
        case "version", "--version":
            print("farsight 0.1.0 (FarsightVNC)")

        case "discover":
            #if canImport(Network)
            var timeout = 4.0
            if let i = args.firstIndex(of: "--timeout"), i + 1 < args.count, let t = Double(args[i + 1]) { timeout = t }
            let browser = NWBrowser(for: .bonjour(type: "_rfb._tcp", domain: nil), using: .tcp)
            let seen = SeenNames()
            browser.browseResultsChangedHandler = { results, _ in
                for r in results {
                    if case let .service(name, _, domain, _) = r.endpoint, seen.insert(name) {
                        print("\(name)\t\(name).\(domain == "local." ? "local" : domain)")
                    }
                }
            }
            browser.start(queue: .main)
            try await Task.sleep(for: .seconds(timeout))
            browser.cancel()
            if seen.count == 0 { print("No computers found.") }
            #else
            fail("discovery is unavailable on this platform")
            #endif

        case "info":
            guard let target = args.first else { fail("usage: farsight info <vnc-url>") }
            let (client, info, tunnel) = try await connect(target)
            print("Name:        \(info.name)")
            print("Size:        \(info.width)×\(info.height)")
            print("Protocol:    RFB \(info.protocolVersion)\(info.isAppleServer ? " (Apple Screen Sharing)" : "")")
            print("Security:    \(info.securityType)")
            let f = info.serverPixelFormat
            print("Pixels:      \(f.bitsPerPixel)bpp depth \(f.depth)\(f.trueColor ? " true-colour" : "")")
            await client.disconnect()
            tunnel?.stop()

        case "screenshot":
            guard args.count >= 2 else { fail("usage: farsight screenshot <vnc-url> <out.png>") }
            let (client, info, tunnel) = try await connect(args[0])
            var wait = 0.0
            if let i = args.firstIndex(of: "--wait"), i + 1 < args.count, let w = Double(args[i + 1]) { wait = w }
            var frame: Framebuffer?
            let start = Date()
            let deadline = start.addingTimeInterval(max(20, wait + 5))
            let waitUntil = start.addingTimeInterval(wait)
            var gotFull = false
            // A static screen sends no further updates, so end the stream ourselves when time is up.
            let watchdog = Task {
                try? await Task.sleep(for: .seconds(max(wait, 0) + 0.5))
                await client.disconnect()
            }
            for await event in client.events {
                if case .framebufferUpdated(let fb, let dirty) = event {
                    frame = fb
                    // The first full (non-incremental) update covers the whole screen.
                    if dirty.width >= fb.width && dirty.height >= fb.height { gotFull = true }
                }
                if case .disconnected(let e) = event {
                    if let e { fail(e.localizedDescription) }
                    break
                }
                if gotFull && Date() >= waitUntil { break }
                if Date() > deadline { break }
            }
            watchdog.cancel()
            if args.contains("--stats") {
                let st = await client.statistics
                print("Updates: \(st.framebufferUpdates), bytes: \(st.bytesReceived)")
                for (enc, n) in st.rectangles.sorted(by: { $0.value > $1.value }) { print("  \(enc): \(n)") }
            }
            await client.disconnect()
            tunnel?.stop()
            guard let frame, let image = frame.makeCGImage() else { fail("no image received") }
            let out = URL(fileURLWithPath: args[1])
            guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                fail("cannot write \(out.path)")
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { fail("cannot write \(out.path)") }
            print("Saved \(info.width)×\(info.height) screenshot of \(info.name) to \(out.path)")

        case "wake":
            guard let mac = args.first else { fail("usage: farsight wake <mac-address>") }
            try WakeOnLAN.wake(mac: mac)
            print("Sent magic packet to \(mac)")

        case "help", "-h", "--help":
            print(usage)

        default:
            fail("unknown command '\(command)'. Run 'farsight help'.")
        }
    } catch {
        fail((error as? LocalizedError)?.errorDescription ?? "\(error)")
    }
    exit(0)
}

final class SeenNames: @unchecked Sendable {
    private var names = Set<String>()
    private let lock = NSLock()
    func insert(_ n: String) -> Bool { lock.withLock { names.insert(n).inserted } }
    var count: Int { lock.withLock { names.count } }
}

Task { await run() }
dispatchMain()
