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
- The SSH tunnel uses `StrictHostKeyChecking=yes`. The first time you connect, Farsight shows the server's fingerprints and remembers them only if you approve: in `~/.ssh/known_hosts` for saved computers, and in `~/.ssh/farsight_known_hosts` (read only by Farsight) for computers opened from a link or Quick Connect, so approving a link never makes other tools trust that key. Agent and X11 forwarding are disabled. The tunnel forwards to a private Unix socket, never to a loopback TCP port other local apps can reach.
- Server-supplied sizes (framebuffer, cursor, clipboard, names, compressed streams) are bounded, so a hostile server can't make Farsight allocate unbounded memory.
- Library-card previews of remote screens are stored with complete file protection, excluded from backups, deleted with the computer, and can be turned off in Settings.
- Passwords and SSH keys are stored only in the system Keychain. Optionally (Settings → *Require Touch ID to use saved passwords*), Farsight asks for Touch ID, Face ID, Optic ID or the device password before it reads a saved password, once per session; turning the option off asks too. Farsight makes this check itself, so it guards against someone at your unlocked computer, not against other software running as you; Keychain-enforced biometrics need a team-signed build.
- SSH passwords reach ssh through `SSH_ASKPASS`, which reads a 0600 file in a private 0700 directory. They never appear on the command line or in ssh's environment. The askpass helper answers only the target server's own password prompt, never a ProxyJump host's. Temporary key and password files are removed as soon as the tunnel is up.
- Each saved password is stored with a digest of where it may be sent (host, port, sign-in method and SSH tunnel). If the library file is changed elsewhere to point a computer at a different host, Farsight asks for the password again instead of sending it. Changes you make in the editor carry the password along. Edit and deletion times in the library are capped at the present, so a far-future timestamp can't make a tampered entry win every sync.
- The macOS app runs without the App Sandbox, because it launches `/usr/bin/ssh` and `/usr/bin/scp`. Other programs running as you can therefore read and modify Farsight's library file; the password binding above limits what that can achieve.
- Computers that aren't saved (links, Quick Connect), and every `ssh://` URL given to the `farsight` CLI unless you pass `--use-ssh-config`, run ssh with `-F none` (your `~/.ssh/config` is ignored), `IdentitiesOnly=yes`, `IdentityAgent=none` and `IdentityFile=none`. The server sees none of your keys, certificates or agent identities, and config forwards or proxy commands never apply to a host only a link named. SSH password sign-in still works.
- Every incoming link asks before connecting. That includes links to saved computers, because they would use saved credentials. Closing a session window never runs the computer's on-disconnect action (lock or log out). Only an explicit Disconnect does.
- Shared clipboard syncs only while the session window is focused. When you connect (or come back to the window) with sharing on, your current clipboard text is sent once, so what you copied beforehand is what ⌘V pastes. Text a server copies while the window is in the background is never applied automatically; Farsight shows *Remote clipboard ready* and you choose *Copy* (or *Get Remote Clipboard*), and anything you copied meanwhile wins. On iPhone, iPad and Vision Pro, where a visible window may not be the one you're typing in, remote text is never applied without that tap. With sharing off, the server's clipboard isn't even fetched. Items that password managers mark as concealed are never sent.
- Server-supplied text (refusal and sign-in failure reasons, desktop names) is sanitized and shortened before display, and saved computers always show the name you gave them, not the server's. The CLI strips terminal escape sequences from everything it prints.
- A link confirmation applies only to the link that was shown; links that arrive while one is pending are ignored. Imported computers get fresh identifiers, so they can never inherit another computer's saved Keychain password.
- Without an SSH tunnel, sessions that leave the local network are marked *Not encrypted*. Local hosts are exempt, as are Tailscale MagicDNS names, and 100.64.0.0/10 addresses only while this device has a Tailscale interface in that range (the same range is carrier-grade NAT space).
- ssh's own error output is sanitized and attributed ("ssh reported: …") before it's shown, since it can include text sent by the server.
- Imported library files never carry SSH key selections or clipboard sharing; you re-enable those per computer.
- Server-supplied sign-in failure text is sanitized, shortened and shown as a quote from the server, not as Farsight's own message.
- Tight JPEG rectangles must be JPEG of exactly the rectangle's size; other image formats are never passed to ImageIO.
- Crash leftovers (ssh processes, staging folders) are cleaned up only when the Farsight process that created them is gone, and an ssh is signalled only if its pid and start time still match.
