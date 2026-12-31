# Security policy

Please **do not open public issues for security problems.** Use GitHub's private vulnerability reporting for this repository instead (*Security* tab → *Report a vulnerability*).

Things we especially want to hear about:
- Memory-safety or denial-of-service bugs in the RFB decoders when a server sends malicious input
- Authentication flaws (VNC DES, Apple DH/AES) or credential leakage, whether into logs, the library file, process arguments or temp files
- SSH tunnel and file-transfer handling

## Design notes

- Classic VNC authentication and unencrypted RFB are **not confidential** on untrusted networks. Use the SSH tunnel, or a VPN such as Tailscale or WireGuard.
- Apple Remote Desktop (Mac account) authentication encrypts your credentials, but it **does not authenticate the server** and the session itself is not encrypted. An attacker on the network path can impersonate the Mac. Off your own network, always use SSH or a VPN.
- Each saved computer is pinned to the sign-in method you chose. A server can't downgrade a Mac-account login to a VNC password or to no authentication.
- The SSH tunnel uses `StrictHostKeyChecking=yes`. The first time you connect, Farsight shows the server's fingerprints and adds them to `~/.ssh/known_hosts` only if you approve. Agent and X11 forwarding are disabled. The tunnel forwards to a private Unix socket, never to a loopback TCP port other local apps can reach.
- Server-supplied sizes (framebuffer, cursor, clipboard, names, compressed streams) are bounded, so a hostile server can't make Farsight allocate unbounded memory.
- Library-card previews of remote screens are stored with complete file protection, excluded from backups, deleted with the computer, and can be turned off in Settings.
- Passwords and SSH keys are stored only in the system Keychain.
- SSH passwords reach ssh through `SSH_ASKPASS`, which reads a 0600 file in a private 0700 directory. They never appear on the command line or in ssh's environment. Temporary key and password files are removed as soon as the tunnel is up.
- Computers that aren't saved (links, Quick Connect) run ssh with `-F none` (your `~/.ssh/config` is ignored), `IdentitiesOnly=yes`, `IdentityAgent=none` and `IdentityFile=none`. The server sees none of your keys, certificates or agent identities, and config forwards or proxy commands never apply to a host only a link named. SSH password sign-in still works.
- Every incoming link asks before connecting. That includes links to saved computers, because they would use saved credentials. Closing a session window never runs the computer's on-disconnect action (lock or log out). Only an explicit Disconnect does.
- Shared clipboard syncs only while the session window is focused. Text a server copies while the window is in the background is never applied automatically; use *Get Clipboard* to take it, and anything you copied meanwhile wins. Items that password managers mark as concealed are never sent.
- Server-supplied text (refusal and sign-in failure reasons, desktop names) is sanitized and shortened before display, and saved computers always show the name you gave them, not the server's. The CLI strips terminal escape sequences from everything it prints.
- A link confirmation applies only to the link that was shown; links that arrive while one is pending are ignored. Imported computers get fresh identifiers, so they can never inherit another computer's saved Keychain password.
- Without an SSH tunnel, sessions that leave the local network are marked *Not encrypted* (Tailscale addresses and local hosts are not).
- Imported library files never carry SSH key selections or clipboard sharing; you re-enable those per computer.
- Server-supplied sign-in failure text is sanitized, shortened and shown as a quote from the server, not as Farsight's own message.
- Tight JPEG rectangles must be JPEG of exactly the rectangle's size; other image formats are never passed to ImageIO.
- Crash leftovers (ssh processes, staging folders) are cleaned up only when the Farsight process that created them is gone, and an ssh is signalled only if its pid and start time still match.
