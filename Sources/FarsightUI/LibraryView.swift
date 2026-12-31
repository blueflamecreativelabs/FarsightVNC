// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import FarsightCore
import FarsightRFB

enum SidebarItem: Hashable {
    case all, favorites, recents, nearby
    case group(UUID)
}

/// The main library: All Computers, Favorites, Recents, Nearby and user Groups.
public struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: SidebarItem? = .all
    @State private var newGroupName = ""
    @State private var isAddingGroup = false
    @State private var renamingGroup: ScreenGroup?
    /// Called when a session should be presented (a window on macOS, full screen on iOS).
    let present: (RemoteSession) -> Void

    public init(present: @escaping (RemoteSession) -> Void) { self.present = present }

    public var body: some View {
        @Bindable var model = model
        @Bindable var library = model.library
        NavigationSplitView {
            List(selection: $selection) {
                Section("Library") {
                    Label("All Computers", systemImage: "square.grid.2x2").tag(SidebarItem.all)
                    Label("Favorites", systemImage: "star").tag(SidebarItem.favorites)
                    Label("Recents", systemImage: "clock").tag(SidebarItem.recents)
                    Label("Nearby", systemImage: "dot.radiowaves.left.and.right").tag(SidebarItem.nearby)
                        .badge(model.nearby.computers.count)
                }
                Section("Groups") {
                    ForEach(library.groups) { g in
                        Label(g.name, systemImage: g.symbolName).tag(SidebarItem.group(g.id))
                            .contextMenu {
                                Button("Rename Group…") { renamingGroup = g; newGroupName = g.name }
                                // Deleting offers Undo (and keeps the computers), so no confirmation.
                                Button("Delete Group", role: .destructive) { model.deleteGroup(g.id) }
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
            VStack(spacing: 0) {
                LibraryBanners()
                detail
            }
            .searchable(text: $library.searchText, prompt: "Search computers")
            .toolbar {
                ToolbarItemGroup {
                    Button { model.isShowingQuickConnect = true } label: {
                        Label("Connect to Address", systemImage: "network")
                    }
                    .keyboardShortcut("k", modifiers: .command)
                    .help("Connect to an address without saving it (⌘K)")
                    Button { model.newScreen() } label: { Label("Add Computer", systemImage: "plus") }
                        .keyboardShortcut("n", modifiers: .command)
                        .help("Add a computer to your library (⌘N)")
                }
            }
        }
        .overlay(alignment: .bottom) { UndoToast() }
        .sheet(isPresented: $model.isShowingEditor) {
            if let s = model.editingScreen {
                ScreenEditorView(screen: s).environment(model)
            }
        }
        .sheet(isPresented: $model.isShowingQuickConnect) {
            QuickConnectView(present: present).environment(model)
        }
        .sheet(isPresented: $model.isShowingSetupGuide) {
            SetupGuideView()
        }
        .sheet(item: $model.pendingLink) { link in
            LinkConfirmationView(link: link, present: present).environment(model)
        }
        .alert("Rename Group", isPresented: Binding(get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } })) {
            TextField("Name", text: $newGroupName)
            Button("Rename") {
                if let g = renamingGroup, !newGroupName.trimmingCharacters(in: .whitespaces).isEmpty {
                    library.renameGroup(g.id, to: newGroupName)
                }
                renamingGroup = nil; newGroupName = ""
            }
            Button("Cancel", role: .cancel) { renamingGroup = nil; newGroupName = "" }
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
        .onAppear {
            model.nearby.start()
            // A new user lands on Nearby, where their Mac most likely already is.
            if model.library.screens.isEmpty && model.library.recents.isEmpty { selection = .nearby }
        }
    }

    @ViewBuilder private var detail: some View {
        switch selection ?? .all {
        case .all:
            ScreenGrid(screens: model.library.filteredScreens, present: present) {
                EmptyLibraryView()
            }
        case .favorites:
            ScreenGrid(screens: model.library.favorites, present: present) {
                ContentUnavailableView("No Favorites", systemImage: "star",
                                       description: Text("Mark a computer as a favorite to pin it here."))
            }
        case .group(let id):
            ScreenGrid(screens: model.library.filteredScreens.filter { $0.groupID == id }, present: present) {
                ContentUnavailableView("Empty Group", systemImage: "folder",
                                       description: Text("Drag computers onto this group in the sidebar."))
            }
        case .recents: RecentsList(present: present)
        case .nearby: NearbyList(present: present)
        }
    }
}

/// Library-level problems that the user must see (never silently "fixed").
struct LibraryBanners: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        VStack(spacing: Space.xs) {
            switch model.library.issue {
            case .unreadable(let backup):
                banner("Your library file couldn't be read. Nothing has been overwritten\(backup == nil ? "" : "; a copy was saved next to it"). Changes won't be saved until you start over.",
                       icon: "exclamationmark.triangle.fill", kind: .warning) {
                    Button("Start Over") { model.library.resetAfterUnreadable() }
                }
            case .newerVersion:
                banner("This library was saved by a newer version of Farsight. It's read-only here so nothing is lost; update Farsight to make changes.",
                       icon: "arrow.up.circle.fill", kind: .info) { EmptyView() }
            case .downloading:
                banner("Downloading your library from iCloud…", icon: "icloud.and.arrow.down", kind: .info) { ProgressView().controlSize(.small) }
            case nil: EmptyView()
            }
            if let notice = model.library.recoveryNotice {
                banner(notice, icon: "doc.badge.clock", kind: .neutral) {
                    Button("OK") { model.library.dismissRecoveryNotice() }
                }
            }
            if let error = model.library.saveError {
                banner(error, icon: "exclamationmark.triangle.fill", kind: .danger) { EmptyView() }
            }
            if let notice = model.storageNotice {
                banner(notice, icon: "icloud.slash", kind: .neutral) { EmptyView() }
            }
        }
    }

    private func banner<A: View>(_ text: String, icon: String, kind: Callout<A>.Kind, @ViewBuilder action: () -> A) -> some View {
        Callout(kind, icon: icon, text, accessory: action)
        .padding(.horizontal, Space.l)
        .padding(.top, Space.s)
    }
}

/// First-run empty state: clear actions, and help turning on Screen Sharing.
struct EmptyLibraryView: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        ContentUnavailableView {
            Label { Text("Nothing on the horizon yet") } icon: { HorizonMark(size: 40).foregroundStyle(.secondary) }
        } description: {
            Text("Add a computer you want to reach, or connect to one by its address.")
        } actions: {
            Button("Add Computer") { model.newScreen() }.buttonStyle(.borderedProminent)
            Button("Connect to Address") { model.isShowingQuickConnect = true }
            Button("How do I set up my Mac?") { model.isShowingSetupGuide = true }.buttonStyle(.borderless)
        }
    }
}

struct ScreenGrid<Empty: View>: View {
    @Environment(AppModel.self) private var model
    let screens: [SavedScreen]
    let present: (RemoteSession) -> Void
    @ViewBuilder let empty: Empty
    @State private var selected: UUID?
    @FocusState private var focused: UUID?

    var body: some View {
        if screens.isEmpty {
            empty
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: cardMin, maximum: 340), spacing: gutter)], spacing: gutter) {
                    ForEach(screens) { s in
                        Button { connect(s) } label: {
                            ScreenCard(screen: s, isSelected: selected == s.id, isFocused: focused == s.id,
                                       isOnline: model.nearby.computers.contains { $0.name == s.bonjourName || "\($0.name).local".lowercased() == s.host.lowercased() })
                        }
                        .buttonStyle(.plain)
                        .focused($focused, equals: s.id)
                        .simultaneousGesture(TapGesture().onEnded { selected = s.id })
                        .draggable(s.id.uuidString)
                        .contextMenu { ScreenContextMenu(screen: s, present: present) }
                        .accessibilityAction(named: "Edit") { model.edit(s) }
                        .accessibilityAction(named: "Connect in Observe Mode") { present(model.makeSession(.saved(s), observe: true)) }
                    }
                }
                .padding(gutter)
                .frame(maxWidth: Size.contentMax)
                .frame(maxWidth: .infinity)
            }
            #if os(macOS)
            .onDeleteCommand {
                if let id = focused ?? selected, let s = model.library.screen(id: id) { model.delete(s) }
            }
            #endif
        }
    }

    private func connect(_ s: SavedScreen) { present(model.makeSession(.saved(s))) }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var compact: Bool { sizeClass == .compact }
    #else
    private var compact: Bool { false }
    #endif
    /// Two columns fit a phone; wide windows get roomier gutters.
    private var cardMin: CGFloat { compact ? 150 : 240 }
    private var gutter: CGFloat { compact ? Space.l : Space.xl }
}

struct ScreenCard: View {
    let screen: SavedScreen
    var isSelected = false
    var isFocused = false
    var isOnline = false
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption) private var dotSize: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let thumbs = ThumbnailStore.shared

    private static let inner = Radius.md, padding = Space.s

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            ZStack(alignment: .bottomTrailing) {
                thumbnail
                    .aspectRatio(16 / 10, contentMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: Self.inner, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Self.inner, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
                    .overlay(RoundedRectangle(cornerRadius: Self.inner, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: isSelected ? 2 : 0))
                    // Keyboard focus: an offset ring, distinct from click selection.
                    .overlay(RoundedRectangle(cornerRadius: Self.inner + 3, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(isFocused ? 0.6 : 0), lineWidth: 3).padding(-4))
                if screen.ssh.enabled {
                    #if os(macOS)
                    Image(systemName: "lock.shield.fill").font(.caption).foregroundStyle(.white)
                        .padding(Space.xs).background(.black.opacity(0.45), in: Circle()).padding(Space.s)
                        .accessibilityLabel("Secured with SSH")
                    #else
                    Label("Needs Mac", systemImage: "lock.shield")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, Space.s).padding(.vertical, Space.xs)
                        .hudBackground(in: Capsule()).padding(Space.s)
                        .accessibilityLabel("Uses an SSH tunnel, which needs Farsight for Mac")
                    #endif
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(screen.name.isEmpty ? screen.address : screen.name).font(.headline).lineLimit(1)
                    Text(screen.address).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    if isOnline {
                        // Shape plus words, not colour alone.
                        Label { Text("Nearby") } icon: {
                            Circle().fill(Color.online).frame(width: dotSize, height: dotSize)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    } else if let last = screen.lastConnectedAt {
                        Text("Last connected \(last, format: .relative(presentation: .named))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if screen.isFavorite {
                    Image(systemName: "star.fill").foregroundStyle(Color.favorite).accessibilityLabel("Favorite")
                }
            }
            .padding(.horizontal, Space.xxs)
        }
        .padding(Self.padding)
        .background(RoundedRectangle(cornerRadius: Radius.concentric(inner: Self.inner, padding: Self.padding), style: .continuous)
            .fill(.background.secondary)
            .shadow(color: .black.opacity(hovering && colorScheme == .light ? 0.15 : 0), radius: 8, y: 2)
            // Shadows vanish on dark backgrounds: lift with a hairline instead.
            .overlay(RoundedRectangle(cornerRadius: Radius.concentric(inner: Self.inner, padding: Self.padding), style: .continuous)
                .strokeBorder(Color.primary.opacity(hovering && colorScheme == .dark ? 0.18 : 0), lineWidth: 1)))
        #if os(visionOS)
        .hoverEffect(.highlight)
        #endif
        .scaleEffect(hovering && !reduceMotion ? 1.02 : 1)
        .motion(Motion.hover, value: hovering)
        .onHover { hovering = $0 }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Connects to this computer")
    }

    @ViewBuilder private var thumbnail: some View {
        let _ = thumbs.revision
        if let img = thumbs.image(for: screen.id) {
            Image(decorative: img, scale: 1).resizable()
        } else {
            PlatformTile(platform: screen.platform)
        }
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

/// One list row style for Recents and Nearby.
struct ComputerRow<Trailing: View>: View {
    let platform: RemotePlatform
    let title: String
    let subtitle: String?
    var badge: String? = nil
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: Space.m) {
            PlatformTile(platform: platform, glyphSize: 14)
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: Radius.sm, style: .continuous))
            VStack(alignment: .leading, spacing: Space.xxs) {
                HStack(spacing: Space.xs) {
                    Text(title).lineLimit(1)
                    if let badge { Image(systemName: badge).font(.caption).foregroundStyle(.secondary) }
                }
                if let subtitle { Text(subtitle).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.vertical, Space.xxs)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct RecentsList: View {
    @Environment(AppModel.self) private var model
    let present: (RemoteSession) -> Void
    var body: some View {
        if model.library.recents.isEmpty {
            ContentUnavailableView("No Recent Connections", systemImage: "clock",
                                   description: Text("Computers you reach by address or link appear here."))
        } else {
            List(model.library.recents) { r in
                Button { connect(r) } label: {
                    ComputerRow(platform: .other, title: r.port == 5900 ? r.host : "\(r.host):\(r.port)",
                                subtitle: r.connectedAt.formatted(.relative(presentation: .named)),
                                badge: r.viaSSH ? "lock.shield" : nil) {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Connect") { connect(r) }
                    // Opens the editor; nothing is added until the user saves.
                    Button("Save to Library…") { model.edit(model.library.screen(from: r)) }
                }
            }
            .toolbar { Button("Clear Recents") { model.clearRecents() } }
        }
    }

    private func connect(_ r: RecentConnection) {
        if r.viaSSH {
            // IPv6 literals need brackets in a URL. Never fall back to a direct connection:
            // that would silently drop the tunnel.
            let host = r.host.contains(":") ? "[\(r.host)]" : r.host
            let user = r.username.map { "\($0.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? $0)@" } ?? ""
            if let u = ConnectionURL(string: "ssh://\(user)\(host):\(r.port)\(r.vncPort.map { "?vnc-port=\($0)" } ?? "")") {
                present(model.open(u))
            } else {
                model.alertMessage = "Couldn't open the SSH connection to \(r.host)."
            }
        } else {
            present(model.makeSession(.address(host: r.host, port: r.port)))
        }
    }
}

struct NearbyList: View {
    @Environment(AppModel.self) private var model
    let present: (RemoteSession) -> Void

    var body: some View {
        if model.nearby.computers.isEmpty {
            TimelineView(.periodic(from: .now, by: 2)) { context in
                let waited = model.nearby.startedAt.map { context.date.timeIntervalSince($0) } ?? 0
                if let error = model.nearby.lastError {
                    ContentUnavailableView {
                        Label("Can't Look for Computers", systemImage: "exclamationmark.triangle")
                    } description: { Text(error) }
                } else if waited < 10 {
                    ContentUnavailableView {
                        Label { Text("Looking for computers…") } icon: { ProgressView().controlSize(.large) }
                    } description: {
                        Text("Macs with Screen Sharing turned on, and VNC servers that advertise on your network, appear here.")
                    }
                } else {
                    ContentUnavailableView {
                        Label("No Computers Found", systemImage: "dot.radiowaves.left.and.right")
                    } description: {
                        Text("Make sure Screen Sharing is on and both devices are on the same network. You can still connect by address.")
                    } actions: {
                        Button("How do I set up my Mac?") { model.isShowingSetupGuide = true }
                        Button("Connect to Address") { model.isShowingQuickConnect = true }
                    }
                }
            }
        } else {
            List(model.nearby.computers) { c in
                Button { present(model.makeSession(.nearby(c))) } label: {
                    ComputerRow(platform: c.platform, title: c.name, subtitle: "Screen Sharing · \(c.domain == "local." ? "this network" : c.domain)") {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Connect") { present(model.makeSession(.nearby(c))) }
                    Button("Save to Library…") {
                        // Saved by Bonjour name, so it keeps working when the address changes.
                        var s = SavedScreen(name: c.name, host: "")
                        s.bonjourName = c.name
                        s.platform = c.platform
                        s.authMethod = c.platform.defaultAuthMethod
                        model.edit(s)
                    }
                }
            }
        }
    }
}

/// Bottom toast offering Undo after a deletion.
struct UndoToast: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        if let d = model.lastDeletion {
            HUDCapsule {
                Text(d.message)
                Button("Undo") { model.undoLastDeletion() }
                    .buttonStyle(.borderless)
                    .keyboardShortcut("z", modifiers: .command)
            }
            .font(.callout)
            .padding(.bottom, Space.xl)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .motion(Motion.overlay, value: model.lastDeletion)
        }
    }
}

/// Asks before following a link to a computer the user hasn't saved.
struct LinkConfirmationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let link: PendingLink
    let present: (RemoteSession) -> Void

    var body: some View {
        ScrollIfNeeded { content }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Label(link.isSaved ? "Connect to “\(link.screen.name)”?" : "Open this connection?", systemImage: "link")
                .font(.title3.bold())
            Text(link.isSaved
                 ? "A link asked Farsight to connect to a computer in your library, using its saved sign-in. Only continue if you opened this link yourself."
                 : "A link asked Farsight to connect to a computer that isn't in your library. Only continue if you trust where the link came from.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: Space.m, verticalSpacing: Space.s) {
                row("Computer", link.screen.ssh.enabled ? "\(link.screen.ssh.host)" : link.screen.address)
                if link.screen.ssh.enabled {
                    row("Through", "SSH port \(link.screen.ssh.port), then VNC port \(link.screen.port)")
                }
                if let user = link.url.username { row("User", user) }
                if link.url.observe { row("Mode", "Observe only") }
            }
            .font(.callout)
            if !link.isSaved && link.screen.ssh.enabled {
                Callout(.info, icon: "key", "Farsight won't offer your SSH keys to this server; you'll be asked for a password if it needs one.")
            }
            if !link.screen.ssh.enabled && NetworkLocality.needsEncryptionWarning(link.screen.host) { UnencryptedNotice() }
            if link.url.password != nil && !link.isSaved {
                Callout(.warning, icon: "exclamationmark.triangle.fill", "The link contains a password. Links can be seen by others; prefer saving the computer instead.")
            }
            HStack {
                Spacer()
                // A link is untrusted input: Return cancels, connecting takes a deliberate click.
                Button("Cancel", role: .cancel) { model.pendingLink = nil; dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .background(EscapeKey { model.pendingLink = nil; dismiss() })
                Button("Connect") {
                    dismiss()
                    if let s = model.confirmPendingLink(id: link.id) { present(s) }
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: 460)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(verbatim: v).font(.callout.monospaced()).textSelection(.enabled)
        }
    }
}

/// Explains how to make a Mac (or other computer) reachable.
struct SetupGuideView: View {
    @Environment(\.dismiss) private var dismiss
    /// Reaching a computer from elsewhere: SSH on the Mac, a VPN everywhere else.
    static var awayStep: String {
        #if os(macOS)
        "To connect from outside your home or office, also turn on Remote Login and use “Connect through SSH” in Farsight, or use a VPN such as Tailscale."
        #else
        "To connect from outside your home or office, use a VPN such as Tailscale or WireGuard on both devices."
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("On the Mac you want to reach") {
                    step(1, "Open System Settings › General › Sharing.")
                    step(2, "Turn on Screen Sharing. Click ⓘ to choose who may connect.")
                    step(3, Self.awayStep)
                    #if os(macOS)
                    Button("Open Sharing Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    #endif
                }
                Section("Linux, Windows and Raspberry Pi") {
                    Text("Install and start a VNC server (for example TigerVNC, x11vnc or RealVNC Server) and note its port, usually 5900.")
                }
                Section("Then, in Farsight") {
                    Text("Computers on your network appear under Nearby. Otherwise choose Add Computer and enter the address.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Set Up a Computer")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }

    private func step(_ n: Int, _ text: String) -> some View {
        Label { Text(text) } icon: { Text("\(n)").font(.callout.bold().monospacedDigit()).frame(width: 22, height: 22).background(Circle().fill(.quaternary)) }
    }
}
