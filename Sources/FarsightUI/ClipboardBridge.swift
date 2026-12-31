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
@MainActor @Observable
final class ClipboardBridge {
    private(set) var lastRemote: String?
    private weak var session: RemoteSession?
    private var timer: Timer?
    #if os(macOS)
    private var changeCount = NSPasteboard.general.changeCount
    #else
    private var changeCount = UIPasteboard.general.changeCount
    #endif

    func attach(to session: RemoteSession) {
        self.session = session
        session.onRemoteClipboard = { [weak self] text in
            guard let self else { return }
            self.lastRemote = text
            if session.sharedClipboard { self.writeLocal(text) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    func detach() {
        timer?.invalidate()
        timer = nil
        session?.onRemoteClipboard = nil
    }

    private func poll() {
        guard let session, session.sharedClipboard, case .connected = session.state else { return }
        #if os(macOS)
        let current = NSPasteboard.general.changeCount
        #else
        let current = UIPasteboard.general.changeCount
        #endif
        guard current != changeCount else { return }
        changeCount = current
        if let text = readLocal(), text != lastRemote { session.sendClipboard(text) }
    }

    /// "Send Clipboard": push the local clipboard now.
    func sendNow() {
        if let text = readLocal() { session?.sendClipboard(text) }
    }

    /// "Get Clipboard": copy the most recent remote clipboard locally.
    func receiveNow() {
        if let lastRemote { writeLocal(lastRemote) }
    }

    private func readLocal() -> String? {
        #if os(macOS)
        return NSPasteboard.general.string(forType: .string)
        #else
        return UIPasteboard.general.string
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
