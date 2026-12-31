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
- **`RFBClient`** is an actor. `start()` runs the handshake: version negotiation (3.3/3.7/3.8; Apple's 3.889 is answered as 3.8), then security selection (`chooseSecurity`: ARD when we have a username, then VNC password, then None), then ClientInit / ServerInit. It sets the pixel format to 32bpp little-endian `0x00RRGGBB`, which maps directly onto a CoreGraphics `byteOrder32Little | noneSkipFirst` bitmap with zero conversion. After that a receive loop decodes server messages and publishes `RFBEvent`s on an `AsyncStream`. Input methods (`sendKey`, `sendPointer`, `scroll`, `sendClipboard`, `requestDesktopSize`) can be called concurrently thanks to actor reentrancy. View-only mode is enforced here, not in the UI.
- **`RectDecoder`** owns the `Framebuffer` (a copy-on-write value type) and the persistent zlib streams (one for ZRLE, one for Zlib, four for Tight). Tight JPEG rectangles decode through ImageIO.
- **`RFBCrypto`**: VNC DES (CommonCrypto, bit-reversed key bytes) and Apple Remote Desktop authentication. ARD works like this: the server's DH parameters go into a Montgomery modular exponentiation in `BigUInt`, MD5 of the shared secret becomes the AES-128-ECB key, and that key encrypts the 64-byte username and 64-byte password blocks.

## FarsightCore: app logic, UI-independent

- **`Library`** (`@Observable`): screens, groups and recents, persisted as JSON in Application Support or the iCloud Drive container. Credentials are deliberately absent. They live in `CredentialStore` (Keychain, optionally synchronizable).
- **`RemoteSession`** (`@Observable`, MainActor): one live connection. It builds the transport (direct, Bonjour, or SSH-forwarded), maps `QualityPolicy` to an `RFBConfiguration`, turns engine events into published state (framebuffer → `CGImage`, cursor, displays), applies display selection by cropping to an ExtendedDesktopSize screen, and runs on-disconnect shortcuts.
- **`GestureInterpreter`**: a pure value type that turns touch gestures into `PointerAction`s. It's fully unit-tested without UIKit.
- **`SSHTunnel` / `SCPUpload`** drive `/usr/bin/ssh` and `/usr/bin/scp`. Passwords go through `SSH_ASKPASS` with an environment variable, never argv. Keys are written to a 0700 temp directory and deleted afterwards.

## FarsightUI

The SwiftUI views are shared across platforms. Only the display surface differs:
- **macOS `RemoteDisplayNSView`**: layer-backed image, key/flags/mouse/scroll capture, `performKeyEquivalent` for ⌘-combinations, a remote cursor through `NSCursor`, debounced remote resize, and file drop.
- **iOS/visionOS `TouchDisplayView`**: gesture recognizers feed `GestureInterpreter`. It implements `UIKeyInput` for the software keyboard and `pressesBegan` for hardware keyboards, and handles hover for mouse and Pencil.

## Testing

- `swift test` runs ~57 Swift Testing cases. A scripted in-memory server covers the handshake and every decoder. The crypto tests include a DES known-answer vector and an ARD round trip with the 1024-bit MODP prime. There are also Core tests for URLs, policy, library persistence, gestures, WoL and SSH arguments.
- **Against real servers:** `farsight screenshot vnc://host out.png --encoding zrle|hextile|zlib|tight|raw --stats` forces each decoder. The decoders were verified pixel-identical against QEMU's built-in VNC server (`qemu-system-x86_64 -display none -vnc 127.0.0.1:7`).
