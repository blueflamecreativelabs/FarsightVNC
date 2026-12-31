# Security policy

Please **do not open public issues for security problems.** Use GitHub's private vulnerability reporting for this repository instead (*Security* tab → *Report a vulnerability*).

Things we especially want to hear about:
- Memory-safety or denial-of-service bugs in the RFB decoders when a server sends malicious input
- Authentication flaws (VNC DES, Apple DH/AES) or credential leakage, whether into logs, the library file, process arguments or temp files
- SSH tunnel and file-transfer handling

## Design notes

- Classic VNC authentication and unencrypted RFB are **not confidential** on untrusted networks. Use the SSH tunnel, or a VPN such as Tailscale or WireGuard.
- Passwords and SSH keys are stored only in the system Keychain.
- SSH passwords are passed through `SSH_ASKPASS` and an environment variable, never on the command line. Temporary key files are created with 0600 permissions and removed after use.
- `StrictHostKeyChecking=accept-new` trusts a host's first key and rejects changed keys.
