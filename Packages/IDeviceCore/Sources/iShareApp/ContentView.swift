import SwiftUI
import FileChannel

struct ContentView: View {
    @StateObject private var store = DeviceStore()
    @StateObject private var browser = BrowserModel()
    @StateObject private var favorites = FavoritesStore()

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store, browser: browser, favorites: favorites)
                .navigationSplitViewColumnWidth(min: 190, ideal: 230)
        } detail: {
            // Status bar is a layout child (not a safeAreaInset overlay) so it can
            // never cover the last list row — Phase 4.0 dogfooding fix.
            VStack(spacing: 0) {
                detailContent
                Divider()
                statusBar
            }
            .searchable(
                text: $browser.query,
                placement: .toolbar,
                prompt: Text("Search in current folder")
            )
        }
        .onAppear {
            store.start()
            Task { await browser.updateResults(using: store.channel) }
        }
        .onChange(of: store.state) { _, _ in
            Task { await browser.updateResults(using: store.channel) }
        }
        .onChange(of: browser.query) { _, _ in
            Task { await browser.updateResults(using: store.channel) }
        }
        .onChange(of: browser.path) { _, _ in
            Task { await browser.updateResults(using: store.channel) }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if let errorText = browser.errorText {
            ContentUnavailableView("Can't open this folder",
                                   systemImage: "exclamationmark.triangle",
                                   description: Text(errorText))
        } else if browser.isLoading && browser.entries.isEmpty {
            ProgressView(browser.isSearchActive ? "Searching…" : "Reading device…")
        } else if browser.isSearchActive && browser.searchFinished && browser.entries.isEmpty {
            ContentUnavailableView.search(text: browser.query)
        } else {
            FileListView(browser: browser, channel: store.channel, favorites: favorites)
        }
    }

    private var title: String {
        if browser.isSearchActive { return "Search: \(browser.query)" }
        return browser.path == "/" ? (store.deviceName ?? "Device") : (browser.path as NSString).lastPathComponent
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                browser.goUp()
            } label: {
                Image(systemName: "chevron.backward")
            }
            .disabled(browser.path == "/" || store.channel == nil)
            .help("Up one level")
        }
        ToolbarItem(placement: .navigation) {
            Button {
                favorites.toggle(browser.path)
            } label: {
                Image(systemName: favorites.isFavorite(browser.path) ? "star.fill" : "star")
            }
            .disabled(store.channel == nil || browser.isSearchActive)
            .help(favorites.isFavorite(browser.path)
                  ? "Remove current folder from Favorites"
                  : "Add current folder to Favorites")
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(store.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if browser.isLoading { ProgressView().controlSize(.small) }
            Text(countText)
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("Sort", selection: $browser.sortKey) {
                ForEach(BrowserModel.SortKey.allCases, id: \.self) { key in
                    Text(key.rawValue).tag(key)
                }
            }
            .pickerStyle(.menu)
            .controlSize(.small)
            .disabled(browser.isSearchActive)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var countText: String {
        if browser.isSearching { return "searching…" }
        if browser.isSearchActive { return "\(browser.entries.count) results" }
        return "\(browser.entries.count) items"
    }

    private var statusColor: Color {
        switch store.state {
        case .connected: return .green
        case .untrusted: return .orange
        case .failed: return .red
        case .connecting: return .yellow
        case .noDevice: return .gray
        }
    }
}

struct SidebarView: View {
    @ObservedObject var store: DeviceStore
    @ObservedObject var browser: BrowserModel
    @ObservedObject var favorites: FavoritesStore

    private let pinnedRoots: [(label: String, path: String, icon: String)] = [
        ("All Files", "/", "folder"),
        ("Photos", "/DCIM", "photo.on.rectangle"),
        ("Downloads", "/Downloads", "arrow.down.circle"),
        ("Recordings", "/Recordings", "waveform"),
        ("Books", "/Books", "book"),
    ]

    var body: some View {
        List(selection: Binding(
            get: { browser.path },
            set: { browser.navigate(to: $0) })) {
            Section("Device") {
                if store.devices.isEmpty {
                    Text("No device").foregroundStyle(.secondary)
                } else {
                    Label(store.deviceName ?? store.devices[0], systemImage: "iphone")
                }
                // Live folder tree: subfolders of the current path, right under
                // the device entry (Phase 4.0 dogfooding feedback).
                FolderTreeSection(browser: browser, channel: store.channel)
            }
            Section("Favorites") {
                if favorites.paths.isEmpty {
                    Text("Star a folder to pin it here")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(favorites.paths, id: \.self) { path in
                        Label((path as NSString).lastPathComponent == "/" ? "Device root" : (path as NSString).lastPathComponent,
                              systemImage: "star.fill")
                            .tag(path)
                            .contextMenu {
                                Button("Remove from Favorites", role: .destructive) {
                                    favorites.remove(path)
                                }
                            }
                    }
                }
            }
            Section("Folders") {
                ForEach(pinnedRoots, id: \.path) { root in
                    Label(root.label, systemImage: root.icon)
                        .tag(root.path)
                }
            }
        }
        .listStyle(.sidebar)
    }
}

/// Subfolders of the current path, rendered under the Device entry.
/// Re-roots automatically when the path changes.
struct FolderTreeSection: View {
    @ObservedObject var browser: BrowserModel
    let channel: LibIMobileChannel?

    @State private var subfolders: [Entry] = []

    var body: some View {
        Group {
            if subfolders.isEmpty {
                Text(browser.isLoading ? " " : "No subfolders here")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(subfolders) { folder in
                    treeRow(folder)
                }
            }
        }
        .task(id: "\(browser.path)|\(channel != nil)") {
            await loadSubfolders()
        }
    }

    private func treeRow(_ folder: Entry) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .foregroundStyle(
                    folder.path == browser.path ? Color.accentColor : Color.secondary.opacity(0.7))
                .font(.callout)
            Text(folder.name)
                .font(.callout)
                .fontWeight(folder.path == browser.path ? .semibold : .regular)
                .lineLimit(1)
        }
        .padding(.leading, 14)
        .contentShape(Rectangle())
        .onTapGesture { browser.navigate(to: folder.path) }
        .contextMenu {
            Button("Open", systemImage: "folder") { browser.navigate(to: folder.path) }
        }
    }

    private func loadSubfolders() async {
        guard let channel else {
            subfolders = []
            return
        }
        let folders = ((try? await channel.list(browser.path)) ?? [])
            .filter { $0.kind == .directory }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        subfolders = folders
    }
}
struct FileListView: View {
    @ObservedObject var browser: BrowserModel
    let channel: LibIMobileChannel?
    @ObservedObject var favorites: FavoritesStore

    var body: some View {
        List(browser.entries) { entry in
            HStack {
                Image(systemName: entry.kind == .directory ? "folder.fill" : "doc")
                    .foregroundStyle(entry.kind == .directory ? Color.accentColor : .secondary)
                VStack(alignment: .leading) {
                    Text(entry.name)
                    Text(subtitle(for: entry))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                browser.open(entry)
            }
            .contextMenu {
                if entry.kind == .directory {
                    Button(
                        favorites.isFavorite(entry.path) ? "Remove from Favorites" : "Add to Favorites",
                        systemImage: favorites.isFavorite(entry.path) ? "star.slash" : "star"
                    ) {
                        favorites.toggle(entry.path)
                    }
                    Button("Open", systemImage: "folder") { browser.open(entry) }
                }
            }
        }
        .listStyle(.inset)
        .overlay {
            if browser.entries.isEmpty && !browser.isSearchActive {
                ContentUnavailableView("Empty folder",
                                       systemImage: "folder",
                                       description: Text("Nothing in \(browser.path)"))
            }
        }
    }

    private func subtitle(for entry: Entry) -> String {
        if browser.isSearchActive {
            return "in \(browser.relativeDirectory(of: entry))"
        }
        if entry.kind == .file {
            return "\(ByteCountFormatter.string(fromByteCount: entry.size ?? 0)) · \(Self.dateText(entry.modifiedAt))"
        }
        return ""
    }

    static func dateText(_ date: Date?) -> String {
        guard let date else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

