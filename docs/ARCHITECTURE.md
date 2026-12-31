# Architecture

```
┌────────────────────────────────────────────────────────────────────┐
│ FarsightMac (macOS app)   Apps/iOS (iPhone/iPad/visionOS)   farsight CLI │
├────────────────────────────────────────────────────────────────────┤
│ FarsightUI  SwiftUI: LibraryView · ScreenEditor · SessionView        │
│             RemoteDisplay (NSView / UIView) · ClipboardBridge        │
├────────────────────────────────────────────────────────────────────┤
│ FarsightCore  Library · RemoteSession · ConnectionURL · NearbyBrowser │
│               CredentialStore · SSHTunnel · SCPUpload · QualityPolicy │
│               GestureInterpreter · RemoteShortcut · WakeOnLAN         │
├────────────────────────────────────────────────────────────────────┤
│ FarsightRFB   RFBClient (actor) · RectDecoder · RFBCrypto · BigUInt   │
│               ByteStream · RFBTransport (NetworkTransport / any)      │
└────────────────────────────────────────────────────────────────────┘
```

## FarsightRFB: the protocol engine

- **`RFBTransport`** is a three-method protocol (`receive`, `send`, `close`). `NetworkTransport` wraps `NWConnection` (host/port or Bonjour endpoint). Tests use `ScriptedTransport`, which replays server bytes from memory. A relay or WebSocket transport only needs to implement these three methods.
- **`RFBClient`** is an actor. `start()` runs the handshake: version negotiation (3.3/3.7/3.8; Apple's 3.889 is answered as 3.8), then security selection (`chooseSecurity`, limited to `RFBConfiguration.allowedSecurityTypes`: ARD when we have a username and password, VNC only when there is no username, None only if allowed; an account password is never downgraded to VNC auth), then ClientInit / ServerInit. A watchdog closes the transport if the server goes silent during the handshake. It sets the pixel format to 32bpp little-endian `0x00RRGGBB`, which maps directly onto a CoreGraphics `byteOrder32Little | noneSkipFirst` bitmap with zero conversion. After that a receive loop decodes server messages and publishes `RFBEvent`s on an `AsyncStream`. Decoded frames don't go through the stream. They're published to a single-slot `FrameSlot` mailbox, and `.frameReady` is only yielded when the slot was empty, so a slow UI coalesces frames instead of queueing them. Because actor methods are reentrant across `await`, outgoing messages are chained through one ordered send task: a key-down can never overtake the key-up queued after it. The session layer feeds input through a single-consumer `AsyncStream` for the same reason. View-only mode is enforced here, not in the UI. All server-controlled sizes are checked against `RFBLimits` before anything is allocated.
- **`RectDecoder`** owns the `Framebuffer` (a copy-on-write value type) and the persistent zlib streams (one for ZRLE, one for Zlib, four for Tight). Tight JPEG rectangles decode through ImageIO.
- **`RFBCrypto`**: VNC DES (CommonCrypto, bit-reversed key bytes) and Apple Remote Desktop authentication. ARD works like this: the server's DH parameters go into a Montgomery modular exponentiation in `BigUInt`, MD5 of the shared secret becomes the AES-128-ECB key, and that key encrypts the 64-byte username and 64-byte password blocks.

## FarsightCore: app logic, UI-independent

- **`Library`** (`@Observable`): screens, groups and recents, persisted as versioned JSON in Application Support or the iCloud Drive container. Saves are coordinated read-merge-writes (per-item `modifiedAt` plus tombstones), so two devices editing at once don't overwrite each other. An unreadable file is backed up and never overwritten, and a file written by a newer version is read-only. Both checks run on every save and reload, not just at launch, because iCloud can deliver either mid-session. Tombstones are kept for 90 days, so a device offline for longer can bring back computers deleted meanwhile. Credentials are deliberately absent. They live in `CredentialStore` (Keychain, optionally synchronizable).
- **`RemoteSession`** (`@Observable`, MainActor): one live connection. It builds the transport (direct, Bonjour, or SSH-forwarded), maps `QualityPolicy` to an `RFBConfiguration`, turns engine events into published state (framebuffer → `CGImage`, cursor, displays), applies display selection by cropping to an ExtendedDesktopSize screen, and runs on-disconnect shortcuts.
- **`GestureInterpreter`**: a pure value type that turns touch gestures into `PointerAction`s. It's fully unit-tested without UIKit.
- **`SSHTunnel` / `SCPUpload`** drive `/usr/bin/ssh` and `/usr/bin/scp` with host-key checking enforced (`HostKeys` resolves the real host with `ssh -G`, checks `known_hosts`, and returns fingerprints for the user to approve). The tunnel forwards VNC to a Unix socket in a 0700 directory, and `NetworkTransport(unixSocketPath:)` connects to it. Passwords are read by an `SSH_ASKPASS` helper from a 0600 file (only the helper's path is in ssh's environment), never argv, and the helper answers only the target server's prompt. Keys are written to the same private directory and deleted once the tunnel is up. A pid file lets the next launch reap a tunnel orphaned by a crash.

## FarsightUI

The SwiftUI views are shared across platforms. Only the display surface differs:
- **macOS `RemoteDisplayNSView`**: layer-backed image, key/flags/mouse/scroll capture, `performKeyEquivalent` for ⌘-combinations, a remote cursor through `NSCursor`, debounced remote resize, and file drop.
- **iOS/visionOS `TouchDisplayView`**: gesture recognizers feed `GestureInterpreter`. It implements `UIKeyInput` for the software keyboard and `pressesBegan` for hardware keyboards, and handles hover for mouse and Pencil.

## Testing

- `swift test` runs the Swift Testing suites (about 120 cases), and they are clean under `--sanitize=thread`. A scripted in-memory server covers the handshake and every decoder. The crypto tests include a DES known-answer vector and an ARD round trip with the 1024-bit MODP prime. There are also Core tests for URLs, policy, library persistence, gestures, WoL and SSH arguments.
- **Against real servers:** `farsight screenshot vnc://host out.png --encoding zrle|hextile|zlib|tight|raw --stats` forces each decoder. The decoders were verified pixel-identical against QEMU's built-in VNC server (`qemu-system-x86_64 -display none -vnc 127.0.0.1:7`).
