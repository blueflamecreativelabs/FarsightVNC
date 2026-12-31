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
- SSH passwords are passed through `SSH_ASKPASS` and an environment variable, never on the command line. Temporary key files are created with 0600 permissions in a private directory and removed as soon as the tunnel is up. Clipboard sharing skips items that password managers mark as concealed.
- `StrictHostKeyChecking=accept-new` trusts a host's first key and rejects changed keys.
