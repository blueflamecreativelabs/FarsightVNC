// SPDX-License-Identifier: GPL-3.0-or-later
// iPhone / iPad / Apple Vision Pro app entry point (built via project.yml / XcodeGen).
import SwiftUI
import FarsightUI
import FarsightCore

@main
struct FarsightApp: App {
    @State private var model = AppModel()
    @State private var active: ActiveSession?
    @State private var showingSettings = false

    struct ActiveSession: Identifiable {
        let session: RemoteSession
        let credentials: (String?, String?)
        var id: UUID { session.id }
    }

    var body: some Scene {
        WindowGroup {
            LibraryView(present: { active = ActiveSession(session: $0, credentials: (nil, nil)) })
                .environment(model)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showingSettings = true } label: { Label("Settings", systemImage: "gear") }
                    }
                }
                .sheet(isPresented: $showingSettings) {
                    NavigationStack { SettingsView().navigationTitle("Settings") }.environment(model)
                }
                .fullScreenCover(item: $active) { a in
                    NavigationStack {
                        SessionView(session: a.session, initialCredentials: a.credentials)
                            .navigationBarTitleDisplayMode(.inline)
                    }
                    .environment(model)
                }
                .onOpenURL { url in
                    if let (session, creds) = model.open(url: url) {
                        active = ActiveSession(session: session, credentials: creds)
                    }
                }
        }
    }
}
