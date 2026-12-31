// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import FarsightCore

enum SidebarItem: Hashable {
    case all, favorites, recents, nearby
    case group(UUID)
}

/// The main library: Favorites, Recents, Nearby, All Screens and user Groups.
public struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: SidebarItem? = .all
    @State private var newGroupName = ""
    @State private var isAddingGroup = false
    /// Called when a session should be presented (a window on macOS, full screen on iOS).
    let present: (RemoteSession) -> Void

    public init(present: @escaping (RemoteSession) -> Void) { self.present = present }

    public var body: some View {
        @Bindable var model = model
        @Bindable var library = model.library
        NavigationSplitView {
            List(selection: $selection) {
                Section("Library") {
                    Label("All Screens", systemImage: "square.grid.2x2").tag(SidebarItem.all)
                    Label("Favorites", systemImage: "star").tag(SidebarItem.favorites)
                    Label("Recents", systemImage: "clock").tag(SidebarItem.recents)
                    Label("Nearby", systemImage: "dot.radiowaves.left.and.right").tag(SidebarItem.nearby)
                }
                Section("Groups") {
                    ForEach(library.groups) { g in
                        Label(g.name, systemImage: g.symbolName).tag(SidebarItem.group(g.id))
                            .contextMenu {
                                Button("Delete Group", role: .destructive) { library.deleteGroup(g.id) }
                            }
                            .dropDestination(for: String.self) { ids, _ in
                                for id in ids.compactMap(UUID.init) { library.move(id, to: g.id) }
                                return true
                            }
                    }
                    Button { isAddingGroup = true } label: { Label("New Group", systemImage: "plus") }
                        .buttonStyle(.borderless)
                }
            }
            .navigationTitle("Farsight")
            #if os(macOS)
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
            #endif
        } detail: {
            detail
                .searchable(text: $library.searchText, prompt: "Search screens")
                .toolbar {
                    ToolbarItemGroup {
                        Button { model.isShowingQuickConnect = true } label: { Label("Quick Connect", systemImage: "bolt") }
                            .keyboardShortcut("k", modifiers: .command)
                        Button { model.newScreen() } label: { Label("New Screen", systemImage: "plus") }
                            .keyboardShortcut("n", modifiers: .command)
                    }
                }
        }
        .sheet(isPresented: $model.isShowingEditor) {
            if let s = model.editingScreen {
                ScreenEditorView(screen: s).environment(model)
            }
        }
        .sheet(isPresented: $model.isShowingQuickConnect) {
            QuickConnectView(present: present).environment(model)
        }
        .alert("New Group", isPresented: $isAddingGroup) {
            TextField("Name", text: $newGroupName)
            Button("Create") {
                if !newGroupName.isEmpty { library.addGroup(ScreenGroup(name: newGroupName)) }
                newGroupName = ""
            }
            Button("Cancel", role: .cancel) { newGroupName = "" }
        }
        .alert("Farsight", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("OK") { model.alertMessage = nil }
        } message: { Text(model.alertMessage ?? "") }
        .onAppear { model.nearby.start() }
    }

    @ViewBuilder private var detail: some View {
        switch selection ?? .all {
        case .all: ScreenGrid(screens: model.library.filteredScreens, present: present, emptyTitle: "No Screens Yet",
                              emptyMessage: "Add a computer with ⌘N, or use Quick Connect (⌘K).")
        case .favorites: ScreenGrid(screens: model.library.favorites, present: present, emptyTitle: "No Favorites",
                                    emptyMessage: "Mark a screen as a favorite to pin it here.")
        case .group(let id):
            ScreenGrid(screens: model.library.filteredScreens.filter { $0.groupID == id }, present: present,
                       emptyTitle: "Empty Group", emptyMessage: "Drag screens onto the group in the sidebar.")
        case .recents: RecentsList(present: present)
        case .nearby: NearbyList(present: present)
        }
    }
}

struct ScreenGrid: View {
    @Environment(AppModel.self) private var model
    let screens: [SavedScreen]
    let present: (RemoteSession) -> Void
    let emptyTitle: String
    let emptyMessage: String

    var body: some View {
        if screens.isEmpty {
            ContentUnavailableView(emptyTitle, systemImage: "display", description: Text(emptyMessage))
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 16)], spacing: 16) {
                    ForEach(screens) { s in
                        ScreenCard(screen: s)
                            .onTapGesture(count: 2) { present(model.makeSession(.saved(s))) }
                            #if os(iOS) || os(visionOS)
                            .onTapGesture { present(model.makeSession(.saved(s))) }
                            #endif
                            .draggable(s.id.uuidString)
                            .contextMenu { ScreenContextMenu(screen: s, present: present) }
                    }
                }
                .padding()
            }
        }
    }
}

struct ScreenCard: View {
    let screen: SavedScreen
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(.quaternary)
                Image(systemName: screen.platform.symbolName).font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
                if screen.ssh.enabled {
                    Image(systemName: "lock.fill").font(.caption).padding(6)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            }
            .aspectRatio(16 / 10, contentMode: .fit)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(screen.name.isEmpty ? screen.host : screen.name).font(.headline).lineLimit(1)
                    Text(screen.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if screen.isFavorite { Image(systemName: "star.fill").foregroundStyle(.yellow) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14).fill(.background.secondary))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Double-tap to connect")
    }
}

struct ScreenContextMenu: View {
    @Environment(AppModel.self) private var model
    let screen: SavedScreen
    let present: (RemoteSession) -> Void
    var body: some View {
        Button("Connect") { present(model.makeSession(.saved(screen))) }
        Button("Connect in Observe Mode") { present(model.makeSession(.saved(screen), observe: true)) }
        if !screen.wakeOnLANAddress.isEmpty { Button("Wake") { model.wake(screen) } }
        Divider()
        Button("Edit…") { model.edit(screen) }
        Button(screen.isFavorite ? "Remove from Favorites" : "Add to Favorites") { model.library.toggleFavorite(screen.id) }
        Button("Duplicate") { _ = model.library.duplicate(screen.id) }
        Menu("Move to Group") {
            Button("None") { model.library.move(screen.id, to: nil) }
            ForEach(model.library.groups) { g in Button(g.name) { model.library.move(screen.id, to: g.id) } }
        }
        if let url = ConnectionURL.url(for: screen) {
            ShareLink("Share Link", item: url)
        }
        Divider()
        Button("Delete", role: .destructive) { model.delete(screen) }
    }
}

struct RecentsList: View {
    @Environment(AppModel.self) private var model
    let present: (RemoteSession) -> Void
    var body: some View {
        if model.library.recents.isEmpty {
            ContentUnavailableView("No Recent Connections", systemImage: "clock",
                                   description: Text("Quick Connect and link connections appear here."))
        } else {
            List(model.library.recents) { r in
                HStack {
                    Image(systemName: r.viaSSH ? "lock.shield" : "bolt.horizontal")
                    VStack(alignment: .leading) {
                        Text(r.port == 5900 ? r.host : "\(r.host):\(r.port)")
                        Text(r.connectedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Connect") { present(model.makeSession(.address(host: r.host, port: r.port))) }
                }
                .contextMenu {
                    Button("Save to Library") { model.edit(model.library.save(recent: r)) }
                }
            }
            .toolbar { Button("Clear") { model.library.clearRecents() } }
        }
    }
}

struct NearbyList: View {
    @Environment(AppModel.self) private var model
    let present: (RemoteSession) -> Void
    var body: some View {
        if model.nearby.computers.isEmpty {
            ContentUnavailableView {
                Label("Looking for Computers…", systemImage: "dot.radiowaves.left.and.right")
            } description: {
                Text("Macs with Screen Sharing turned on, and VNC servers that advertise over Bonjour, appear here automatically.")
            }
        } else {
            List(model.nearby.computers) { c in
                HStack {
                    Image(systemName: c.platform.symbolName)
                    Text(c.name)
                    Spacer()
                    Button("Connect") { present(model.makeSession(.nearby(c))) }
                }
                .contextMenu {
                    Button("Save to Library") {
                        var s = SavedScreen(name: c.name, host: "\(c.name).local")
                        s.platform = c.platform
                        model.edit(s)
                    }
                }
            }
        }
    }
}
