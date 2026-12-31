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
    @Environment(\.scenePhase) private var scenePhase

    struct ActiveSession: Identifiable {
        let session: RemoteSession
        var id: UUID { session.id }
    }

    var body: some Scene {
        WindowGroup {
            LibraryView(present: { active = ActiveSession(session: $0) })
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
                        SessionView(session: a.session)
                            .navigationBarTitleDisplayMode(.inline)
                    }
                    .environment(model)
                }
                .onOpenURL { url in
                    if let session = model.open(url: url) { active = ActiveSession(session: session) }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.checkAllConnections() }
        }
    }
}
