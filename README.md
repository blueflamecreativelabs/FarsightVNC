<p align="center"><img src="docs/images/icon-1024.png" width="144" alt="Farsight app icon: a screen rising over a glowing horizon"></p>

<h1 align="center">Farsight</h1>

<p align="center"><strong>See and control your computers from anywhere.</strong><br>
An open-source VNC / Screen Sharing client for Mac, iPhone, iPad and Apple Vision Pro, written in pure Swift.</p>

Farsight aims for the polish people expect from native Apple-platform remote-desktop apps: a library of your computers, automatic discovery, Mac-account sign-in, touch and trackpad cursor modes, a shared clipboard, multi-display selection and SSH tunneling. Every byte of the protocol stack is open and auditable.

> Farsight is an independent project. It is not affiliated with, endorsed by, or connected to Edovia Inc. or its *Screens* app. All product names are trademarks of their respective owners.

## Highlights

- **Pure-Swift RFB engine** (`FarsightRFB`): RFB 3.3 / 3.7 / 3.8, plus Apple's 3.889 handshake. It decodes **Tight (incl. JPEG), ZRLE, Hextile, Zlib, RRE, CopyRect and Raw**, and supports the Cursor, DesktopSize, ExtendedDesktopSize, LastRect, DesktopName and **Extended Clipboard (UTF-8)** pseudo-encodings. No C VNC library.
- **Sign in to a Mac with your account name and password** (Apple Remote Desktop Diffie-Hellman / AES auth, security type 30), or with a classic VNC password.
- **Library**: saved computers with live previews, groups, favorites, tags, search, Recents, and **Nearby** Bonjour discovery of Macs with Screen Sharing enabled.
- **Quick Connect** and **links**: `farsight://` and `vnc://` links from other apps, and `ssh://` addresses in Quick Connect and the CLI, with `?observe=true`, `?ssh-key=`, `?guest=true` and `?vnc-port=`.
- **Secure connections** through an SSH tunnel (macOS) with a key, ssh-agent or a Keychain-saved password. Farsight shows a new server's fingerprint and asks before trusting it.
- **Shared clipboard** in both directions, plus manual *Send / Get Clipboard*. ⌘V pastes on any computer: Farsight sends Ctrl+V to Windows and Shift+Insert to Linux.
- **Multi-display**: show all displays or a single one (⌃⇧0 … ⌃⇧9), remember the last display, or resize the remote desktop to fit your window.
- **Adaptive quality**: reduce quality *Always*, *Only When Connecting Remotely* or *Never*, with Lossless / High / Balanced / Low image settings.
- **Touch & Trackpad cursor modes** on iPhone and iPad: multi-finger taps and drags, two-finger scroll, pinch to zoom, three-finger swipes for Mission Control and Spaces, edge swipes to reveal the Dock and menu bar, Hot Corners, a hardware keyboard and pointer, and a shortcut bar.
- **Observe mode** (view only), **on-disconnect actions** (lock screen or log out), **Wake-on-LAN**, drag-and-drop **file upload over SSH**, multiple simultaneous session windows, and a live statistics overlay.
- **`farsight` CLI**: `discover`, `info`, `screenshot` and `wake`, for scripting and diagnostics.

See **[docs/FEATURES.md](docs/FEATURES.md)** for the full feature matrix, including what is not built yet.

*The repository and bundle identifiers use the name FarsightVNC.*

## Requirements

| | Minimum |
|---|---|
| Mac app | macOS 14 Sonoma |
| iPhone / iPad | iOS / iPadOS 17 |
| Apple Vision Pro | visionOS 1 |
| Building | Xcode 16+ / Swift 6 toolchain |

**Remote computers:**
- **Macs:** turn on *System Settings › General › Sharing › Screen Sharing*. For SSH and file upload, also turn on *Remote Login*.
- **Windows, Linux, Raspberry Pi:** any RFB server, such as TigerVNC, TightVNC, UltraVNC, RealVNC, x11vnc, wayvnc or QEMU.

## Build & run

```sh
git clone https://github.com/blueflamecreativelabs/FarsightVNC.git
cd FarsightVNC

swift build && swift test           # engine, core and UI libraries + test suite
swift run FarsightVNC               # run the Mac app unbundled
scripts/make-app.sh                 # → build/FarsightVNC.app (registers URL schemes)
swift run farsight help             # CLI
```

Without a signing certificate, every build looks like a new app to the Keychain, which then asks for your login password before using a saved password. Run `scripts/make-local-signing-cert.sh` once: it creates a self-signed "Farsight Local Signing" certificate in your login keychain, `make-app.sh` signs with it from then on, and **Always Allow** keeps working across rebuilds.

**iPhone, iPad and Vision Pro:** generate the Xcode project with [XcodeGen](https://github.com/yonaskolb/XcodeGen), then pick your team and run.

```sh
brew install xcodegen
xcodegen generate
open FarsightVNC.xcodeproj
```

## Links (URL schemes)

| URL | Does |
|---|---|
| `farsight://Studio-Mac` | Opens the saved computer named (or with host) `Studio-Mac` |
| `vnc://[user[:pass]@]host[:port]` | Connects to an unsaved computer (default port 5900) |
| `ssh://[user[:pass]@]sshhost[:sshport]` | Connects through an SSH tunnel to the VNC server on that host (Mac only). The user and password are for SSH. Type it into Quick Connect or pass it to the CLI; Farsight doesn't claim `ssh://` links system-wide, so Terminal keeps handling those. |

Query options (case-sensitive): `observe=true` (view only), `ssh-key=<stored key name>` (honoured only in Quick Connect for a saved computer), `guest=true`, `vnc-port=<port>`. URL-encode values that contain spaces. *Share Link* never includes your password.

Every link shows where it goes and asks before connecting, including links to computers in your library; Return cancels. Links can't choose one of your stored SSH keys or offer your ssh-agent identities, and they never get file upload or shared-clipboard access until you save the computer.

## CLI

```sh
farsight discover                                   # Bonjour scan for Screen Sharing / VNC
farsight info vnc://studio.local                    # name, size, protocol, security type
farsight screenshot vnc://10.0.1.5 shot.png --wait 2 --stats
farsight screenshot ssh://me@gateway?vnc-port=5901 shot.png
farsight wake a4:83:e7:12:34:56
```

Passwords come from `$FARSIGHT_PASSWORD` or an interactive prompt. They are never passed as arguments.

## Project layout

```
Sources/
  FarsightRFB/     Protocol engine: handshake, security (VNC DES, Apple DH/AES), decoders, client actor
  FarsightCore/    Library, URL schemes, Bonjour, Keychain, SSH tunnel, quality policy, gestures, sessions
  FarsightUI/      SwiftUI for macOS / iOS / visionOS: library, editor, session, touch & keyboard input
  FarsightMac/     Mac app entry point
  farsight-cli/    Command-line tool
Apps/              iOS & macOS app shells and Info.plists (XcodeGen: project.yml)
Tests/             Swift Testing suites with an in-memory scripted RFB server
docs/              FEATURES.md, ARCHITECTURE.md
```

Read **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)** for how the pieces fit together.

## Contributing

Issues and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first, and report security problems privately as described in [SECURITY.md](SECURITY.md).

## License

Farsight is free software: you can redistribute it and/or modify it under the terms of the **GNU General Public License v3.0 or later**. See [LICENSE](LICENSE).

Copyright © 2026 Blue Flame Creative Labs and contributors.
