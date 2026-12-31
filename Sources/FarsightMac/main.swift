// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import SwiftUI
import FarsightUI
import FarsightCore

/// Session windows are keyed by session ID; the session itself lives in AppModel.
struct FarsightMacApp: App {
    @State private var model = AppModel()
    @Environment(\.openWindow) private var openWindow
    @State private var pendingCredentials: [UUID: (String?, String?)] = [:]

    var body: some Scene {
        WindowGroup("Farsight", id: "library") {
            LibraryView(present: { session in openWindow(value: session.id) })
                .environment(model)
                .frame(minWidth: 720, minHeight: 460)
                .onOpenURL { url in
                    if let (session, creds) = model.open(url: url) {
                        pendingCredentials[session.id] = creds
                        openWindow(value: session.id)
                    }
                }
        }
        .commands {
            SessionCommands()
        }
        .handlesExternalEvents(matching: ["farsight", "vnc", "ssh"])

        WindowGroup("Session", for: UUID.self) { $id in
            if let id, let session = model.session(id) {
                SessionView(session: session, initialCredentials: pendingCredentials[id] ?? (nil, nil))
                    .environment(model)
                    .frame(minWidth: 480, minHeight: 320)
            } else {
                ContentUnavailableView("Session Ended", systemImage: "display")
            }
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            SettingsView().environment(model)
        }
    }
}

// When run unbundled via `swift run FarsightVNC`, become a regular foreground app with a Dock icon.
if Bundle.main.bundleIdentifier == nil { NSApplication.shared.setActivationPolicy(.regular) }
FarsightMacApp.main()
