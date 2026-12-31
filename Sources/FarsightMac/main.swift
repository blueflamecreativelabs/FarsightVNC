// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import FarsightUI
import FarsightCore

/// Quits cleanly: confirms when sessions are live, and stops every ssh tunnel before exiting.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.model?.checkAllConnections() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.hasActiveSessions else { return .terminateNow }
        let alert = NSAlert()
        let n = model.activeSessionCount
        alert.messageText = n == 1 ? "Quit and disconnect from 1 computer?" : "Quit and disconnect from \(n) computers?"
        alert.informativeText = "Your remote sessions will end."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.terminateAll()
    }
}

/// Session windows are keyed by session ID; the session itself lives in AppModel.
struct FarsightMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Farsight", id: "library") {
            LibraryView(present: { session in openWindow(value: session.id) })
                .environment(model)
                .frame(minWidth: 720, minHeight: 460)
                .onAppear { delegate.model = model }
                .onOpenURL { url in
                    if let session = model.open(url: url) { openWindow(value: session.id) }
                }
        }
        .commands {
            SessionCommands()
        }
        .handlesExternalEvents(matching: ["farsight", "vnc"])

        WindowGroup("Session", for: UUID.self) { $id in
            if let id, let session = model.session(id) {
                SessionView(session: session)
                    .environment(model)
                    .frame(minWidth: 480, minHeight: 320)
            } else {
                // A window macOS restored from a previous run has no session: close it.
                OrphanSessionWindow()
            }
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            SettingsView().environment(model)
        }
    }
}

/// Closes itself; sessions are never restored (that would reconnect without being asked).
struct OrphanSessionWindow: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Color.clear.frame(width: 1, height: 1).onAppear { dismiss() }
    }
}

// Session windows must not come back at launch; this has to be registered before the app starts.
UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])

// When run unbundled via `swift run FarsightVNC`, become a regular foreground app with a Dock icon.
if Bundle.main.bundleIdentifier == nil { NSApplication.shared.setActivationPolicy(.regular) }
FarsightMacApp.main()
