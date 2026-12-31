# Feature matrix

This matrix comes from a feature survey of a commercial Apple-platform VNC client (Edovia's *Screens 5*). It maps each capability to its status in Farsight. Some of that client's features ride on proprietary Apple Screen Sharing extensions or on hosted services. Those are marked accordingly, along with the open approach Farsight takes or plans.

Legend: ✅ implemented · 🟡 partial · 🗺️ roadmap · 🔒 relies on a proprietary protocol or service (open alternative noted)

## Connecting

| Capability | Status | Notes |
|---|---|---|
| Saved screens ("Custom Screens"): host, IP, port | ✅ | `SavedScreen`, persisted as JSON. Tolerant decoding for forward compatibility |
| Groups | ✅ | Create, delete, move, drag-and-drop onto a sidebar group |
| Favorites, tags, search | ✅ | Favorites sort first. Search matches name, host and tags |
| Recents / temporary links | ✅ | Quick Connect and URL connections are kept (max 25) and can be promoted to saved screens |
| Nearby (Bonjour) discovery | ✅ | `_rfb._tcp` via Network.framework, shown under *Nearby* |
| Quick Connect | ✅ | Host, host:port, IPv6, or any supported URL |
| URL schemes | ✅ | `farsight://`, `vnc://`, `ssh://` with `observe`, `ssh-key`, `guest`, `vnc-port` |
| Shareable links (no password) | ✅ | Context menu › Share Link |
| Multiple simultaneous sessions | ✅ | One window per session on macOS |
| SSH tunnel | ✅ macOS · 🗺️ iOS | macOS drives the system OpenSSH client (`~/.ssh/config`, agent, strict known_hosts with in-app fingerprint approval, Keychain-saved passwords via askpass). iOS needs an embedded SSH stack (swift-nio-ssh) |
| Named SSH keys | ✅ | Imported into the Keychain, selectable per screen or via `?ssh-key=` |
| Account-based remote access relay | 🔒 / 🗺️ | The commercial client uses its own hosted relay. Today use SSH, Tailscale, WireGuard or port forwarding. A self-hostable *Farsight Relay* is on the roadmap |
| Tailscale device listing | 🗺️ | Tailscale addresses already work in Quick Connect. API-based device import is planned |
| Wake-on-LAN | ✅ | Per-screen MAC address, plus `farsight wake` (not in the reference app) |

## Authentication & privacy

| Capability | Status | Notes |
|---|---|---|
| VNC password | ✅ | RFC 6143 DES challenge. Tested against a real QEMU server |
| Mac account (username + password) | ✅ | Apple Remote Desktop DH + AES-128 (security type 30). Unit-tested end-to-end with a simulated server |
| No authentication | ✅ | Accepted only when the server offers it. Authenticated types are preferred when credentials exist |
| Credentials in Keychain | ✅ | Never written to the library file. Optional iCloud Keychain sync |
| Prompt for missing / rejected credentials | ✅ | With "Remember in Keychain" |
| Guest access (`guest=true`) | 🟡 | Connects without credentials. Apple's "ask to control" guest flow uses newer proprietary security types |
| Curtain mode (blank the remote Mac's screen) | 🔒 | Apple Remote Desktop–only extension. Not available over standard RFB |
| Face ID / Touch ID app lock | 🗺️ | |
| Newer Apple security types (33/35/36) | 🗺️ | Type 30 works when the Mac offers it |
| VeNCrypt / TLS | 🗺️ | Use SSH for encryption today |

## Display

| Capability | Status | Notes |
|---|---|---|
| Scale to fit, HiDPI rendering | ✅ | CALayer aspect-fit. Trilinear minification |
| Multi-display selection | ✅ | Uses ExtendedDesktopSize screen layout. All displays or one (⌃⇧0…9). Toolbar picker |
| Remember last display | ✅ | Per screen |
| Display selection by port (PC servers) | ✅ | Set the port (5900, 5901, …) per screen |
| Resize remote desktop to fit window | ✅ | `SetDesktopSize` when the server supports it (TigerVNC, QEMU, …). Apple servers don't support it |
| Adaptive quality: Always / Only When Remote / Never | ✅ | `QualityPolicy` + `NetworkLocality` (RFC 1918, link-local and `.local` count as local. CGNAT/Tailscale counts as remote) |
| Image quality levels | ✅ | Lossless (ZRLE first), High, Balanced, Low (Tight JPEG 8/5/2) |
| Live quality change | ✅ | Re-sends SetEncodings mid-session |
| Local cursor rendering | ✅ | Cursor pseudo-encoding → native NSCursor |
| Pinch to zoom (touch) | ✅ | 1–5×, follows the cursor when zoomed |
| Statistics overlay | ✅ | Bytes, updates, encodings in use |
| High-performance mode, remote audio, virtual displays | 🔒 | Proprietary Apple Screen Sharing modes |
| AirPlay / external display | 🗺️ | |

## Input

| Capability | Status | Notes |
|---|---|---|
| Full keyboard (macOS) | ✅ | Special keys, F-keys, modifiers, ⌘-combinations forwarded. Stuck-key protection on focus loss |
| Command key mapping | ✅ | Meta (Mac servers) or Super (Windows/Linux), per screen |
| Mouse: left, right, middle, ⌃-click, drag | ✅ | |
| Scroll wheel and trackpad scrolling, horizontal | ✅ | Precise deltas accumulated into wheel steps |
| Touch mode / Trackpad mode | ✅ | `GestureInterpreter` (unit-tested) |
| Tap = click, 2-finger = right, 3-finger = middle, double tap | ✅ | |
| Touch-and-hold drag (1/2/3 fingers = left/right/middle) | ✅ | |
| Two-finger scroll | ✅ | |
| Three-finger swipes → Mission Control, App Windows, Spaces | ✅ | Mac targets only |
| Edge swipes (Dock / menu bar), Hot Corners | ✅ | |
| Hardware keyboard on iPad | ✅ | UIKey HID usage mapping |
| Mouse / trackpad / Pencil hover on iPad | ✅ | |
| Shortcut bar with sticky modifiers | ✅ | |
| Remote shortcut menu | ✅ | Spotlight, App Switcher, Mission Control, Ctrl-Alt-Del, … |
| Dictation | ✅ | System dictation inserts text through `UIKeyInput` |
| International layouts | 🟡 | Characters are sent as Unicode keysyms. Per-layout scancode mapping is planned |
| Observe mode (view only) | ✅ | Toggle, `?observe=true`, or per screen. Enforced in the engine |
| Apple Pencil–specific actions, Vision Pro gaze gestures | 🗺️ | |
| Toolbar customization | 🗺️ | |

## Clipboard & files

| Capability | Status | Notes |
|---|---|---|
| Shared clipboard (two-way, automatic) | ✅ | Text. UTF-8 via Extended Clipboard, Latin-1 fallback |
| Send / Get Clipboard (manual) | ✅ | |
| Rich text / images on the clipboard | 🗺️ | Extended Clipboard RTF / HTML / DIB formats |
| File upload by drag and drop | ✅ macOS | Over SSH (`scp`) to `~/Desktop` (configurable). Works with any OpenSSH server, not just Macs |
| File download / Apple-native transfer | 🔒 / 🗺️ | Apple's channel is proprietary. SFTP browser planned |

## Sync, automation & other

| Capability | Status | Notes |
|---|---|---|
| iCloud or on-device library storage | ✅ signed builds | iCloud Drive container with merge-on-save. Unsigned builds (`swift run`, `make-app.sh` without an identity) lack the entitlement and fall back to on-device storage, and the app says so |
| Library export / import (JSON) | ✅ | Not in the reference app |
| On-disconnect actions | ✅ | Lock screen, log out |
| Siri / Shortcuts / widgets | 🗺️ | App Intents |
| Session selection (shared vs. background session) | 🔒 | Apple-specific |
| Command-line tool | ✅ | `farsight discover / info / screenshot / wake` (not in the reference app) |
