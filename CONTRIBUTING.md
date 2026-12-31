# Contributing to Farsight VNC

Thanks for helping. Here's how we work:

1. **Open an issue first** for anything bigger than a small fix, so we can agree on the approach.
2. **Branch from `main`.** Never commit directly to it; all changes go through pull requests.
3. **Keep the layers clean:** protocol work goes in `FarsightRFB` (no UI imports), app logic in `FarsightCore`, and views in `FarsightUI`.
4. **Add tests.** Protocol changes need a `ScriptedTransport` test. Logic changes need a unit test. Run `swift build && swift test` before pushing.
5. **Test against a real server** when you touch the engine. QEMU's built-in VNC server is the quickest option:
   `qemu-system-x86_64 -display none -vnc 127.0.0.1:7` then `swift run farsight screenshot vnc://127.0.0.1:5907 out.png --stats`.
6. **Licensing:** by contributing you agree your work is licensed under GPL-3.0-or-later. Start new files with `// SPDX-License-Identifier: GPL-3.0-or-later`.
7. **Clean-room rule:** implement from public specifications (RFC 6143, the community RFB protocol docs) and your own observations of network behavior. Do not contribute code, assets or text copied from proprietary products.

## Code style

- Swift 6 language mode with strict concurrency. Prefer actors and value types.
- Use `// MARK:` sections. Doc comments should explain *why*, not restate the code.
- Never log or persist passwords or private keys.

## Reporting bugs

Include the server software and version (e.g. "macOS 15 Screen Sharing", "TigerVNC 1.14"), the Farsight version, and the output of `farsight info <url>` and `farsight screenshot ... --stats` if possible.
