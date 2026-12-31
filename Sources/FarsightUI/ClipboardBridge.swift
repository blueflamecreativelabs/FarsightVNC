// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Observation
import FarsightCore
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Two-way clipboard sync between the local pasteboard and a session.
///
/// Sync happens only while the session's window is the one the user is working in: a remote
/// computer can't rewrite the local clipboard behind the user's back (pastejacking), and
/// what the user copies in other apps isn't streamed to every open session.
@MainActor @Observable
final class ClipboardBridge {
    private(set) var lastRemote: String?
    private(set) var isActive = false
    /// Remote text that arrived while the window wasn't focused. It is never applied on its
    /// own: "Get Clipboard" copies it, so a server can't plant text for the user's next paste.
    private(set) var hasPendingRemote = false
    private weak var session: RemoteSession?
    private var timer: Timer?
    /// Last text sent to the remote side, so the same copy isn't sent twice.
    private var lastSent: String?
    private var wasConnected = false
    #if os(macOS)
    private var changeCount = NSPasteboard.general.changeCount
    #else
    private var changeCount = UIPasteboard.general.changeCount
    #endif

    /// Whether remote text may be written to the pasteboard without asking. On iOS, iPadOS and
    /// visionOS, "active" only means visible: in Split View, Stage Manager or a visionOS space,
    /// the user may be typing in another app, so remote text always waits for *Get Clipboard*.
    private static var autoApplyRemote: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    func attach(to session: RemoteSession) {
        detach()
        self.session = session
        session.onRemoteClipboard = { [weak self, weak session] text in
            guard let self, let session else { return }
            guard session.sharedClipboard else { return }
            self.lastRemote = text
            self.lastSent = nil // the remote clipboard no longer holds what was sent last
            if self.isActive && Self.autoApplyRemote {
                self.writeLocal(text); self.hasPendingRemote = false
            } else {
                self.hasPendingRemote = true
            }
        }
        session.onClipboardCommand = { [weak self] command in
            guard let self else { return }
            switch command {
            case .send: self.sendNow()
            case .receive: self.receiveNow()
            case .willPaste: self.syncLocal()
            }
        }
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        // .common keeps polling while a menu is open or the window is being dragged.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Call when the session window gains or loses focus (or the app goes to the background).
    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        // Coming back: whatever is on the local clipboard now is what the user means to paste.
        if active { syncLocal() }
    }

    func detach() {
        timer?.invalidate()
        timer = nil
        session?.onRemoteClipboard = nil
        session?.onClipboardCommand = nil
    }

    private func poll() {
        guard let session else { return }
        let connected = session.state == .connected
        defer { wasConnected = connected }
        // Just connected (or reconnected): the server starts with an empty clipboard, so send
        // what is already on the local one, even though it was copied before connecting.
        if connected && !wasConnected { lastSent = nil; syncLocal(); return }
        #if os(macOS)
        let current = NSPasteboard.general.changeCount
        #else
        let current = UIPasteboard.general.changeCount
        #endif
        guard current != changeCount else { return }
        syncLocal()
    }

    /// Sends the local clipboard if sharing is on, this session is the one in use, and the text
    /// isn't already on the remote side (sent before, or just received from it).
    private func syncLocal() {
        guard isActive, let session, session.sharedClipboard, session.state == .connected else { return }
        #if os(macOS)
        changeCount = NSPasteboard.general.changeCount
        #else
        changeCount = UIPasteboard.general.changeCount
        #endif
        guard let text = readLocal(), text != lastSent, text != lastRemote else { return }
        send(text)
    }

    private func send(_ text: String) {
        session?.sendClipboard(text)
        lastSent = text
        // The user's own copy is newer than anything waiting from the remote side.
        hasPendingRemote = false
    }

    /// Drops waiting remote text (e.g. sharing was turned off).
    func discardPending() { hasPendingRemote = false; lastRemote = nil }

    /// "Send Clipboard": push the local clipboard now.
    func sendNow() {
        guard let session, session.sharedClipboard else { return }
        if let text = readLocal() { send(text) }
    }

    /// "Get Clipboard": copy the most recent remote clipboard locally.
    func receiveNow() {
        guard session?.sharedClipboard == true else { return }
        if let lastRemote { writeLocal(lastRemote) }
        hasPendingRemote = false
    }

    /// Password managers mark secrets as concealed/transient (nspasteboard.org); never send those.
    private static let privateTypes: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
    ]

    private func readLocal() -> String? {
        #if os(macOS)
        let pb = NSPasteboard.general
        if let types = pb.types, types.contains(where: { Self.privateTypes.contains($0.rawValue) }) { return nil }
        return pb.string(forType: .string)
        #else
        let pb = UIPasteboard.general
        if pb.types.contains(where: { Self.privateTypes.contains($0) }) { return nil }
        // Reading triggers the iOS paste banner, so only read when there is text to read.
        guard pb.hasStrings else { return nil }
        return pb.string
        #endif
    }

    private func writeLocal(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        changeCount = NSPasteboard.general.changeCount
        #else
        UIPasteboard.general.string = text
        changeCount = UIPasteboard.general.changeCount
        #endif
    }
}
