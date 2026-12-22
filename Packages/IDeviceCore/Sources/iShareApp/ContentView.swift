import SwiftUI
import FileChannel

struct ContentView: View {
    @ObservedObject var store: DeviceStore
    @ObservedObject var browser: BrowserModel
    @ObservedObject var bookmarks: BookmarkStore
    @ObservedObject var tree: FolderTreeModel

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store, browser: browser, bookmarks: bookmarks, tree: tree)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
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
        .onChange(of: store.state) { _, newState in
            Task {
                await browser.updateResults(using: store.channel)
                await tree.reloadRoot(using: store.channel)
                await tree.reveal(browser.path, using: store.channel)
            }
        }
        .onChange(of: browser.path) { _, newPath in
            Task {
                await browser.updateResults(using: store.channel)
                await tree.reveal(newPath, using: store.channel)
            }
        }
        .onChange(of: browser.query) { _, _ in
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
            FileListView(browser: browser, bookmarks: bookmarks)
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
                bookmarks.toggle(browser.path)
            } label: {
                Image(systemName: bookmarks.isBookmarked(browser.path) ? "bookmark.fill" : "bookmark")
            }
            .disabled(store.channel == nil || browser.isSearchActive)
            .help(bookmarks.isBookmarked(browser.path)
                  ? "Remove current folder from Bookmarks (⌘D toggles)"
                  : "Bookmark current folder (⌘D)")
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
    @ObservedObject var bookmarks: BookmarkStore
    @ObservedObject var tree: FolderTreeModel

    var body: some View {
        List {
            // Everything for a device lives under its own name — shortcuts and
            // structure together — because there can be more than one device.
            // (Phase 4.0 dogfooding feedback #5.)
            Section(store.devices.isEmpty ? "Device" : (store.deviceName ?? store.devices[0])) {
                if store.devices.isEmpty {
                    Text("No device connected — plug in your iPhone").foregroundStyle(.secondary)
                } else {
                    shortcutRow("Photos", path: "/DCIM", icon: "photo.on.rectangle")
                    shortcutRow("Downloads", path: "/Downloads", icon: "arrow.down.circle")
                    shortcutRow("Recordings", path: "/Recordings", icon: "waveform")
                    shortcutRow("Books", path: "/Books", icon: "book")

                    Divider()

                    // The full folder structure, rooted at "/", lazy-loaded,
                    // ancestors of the current path kept expanded.
                    if store.channel != nil {
                        if tree.rootFolders.isEmpty {
                            HStack { ProgressView().controlSize(.mini); Text(" ").font(.caption) }
                        } else {
                        FolderTreeNodes(
                            folders: tree.rootFolders,
                            depth: 0,
                            tree: tree,
                            browser: browser,
                            bookmarks: bookmarks,
                            channel: store.channel
                        )
                        }
                    }
                }
            }
            Section("Bookmarks") {
                if bookmarks.paths.isEmpty {
                    Text("Bookmark folders with ⌘D or the ★ button")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(bookmarks.paths, id: \.self) { path in
                        Label(path == "/" ? "Device root" : (path as NSString).lastPathComponent,
                              systemImage: "bookmark.fill")
                            .contentShape(Rectangle())
                            .onTapGesture { browser.navigate(to: path) }
                            .contextMenu {
                                Button("Remove from Bookmarks", role: .destructive) {
                                    bookmarks.remove(path)
                                }
                            }
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    /// Friendly aliases for common device folders. They navigate; the tree
    /// below carries the expandable structure.
    private func shortcutRow(_ label: String, path: String, icon: String) -> some View {
        Label(label, systemImage: icon)
            .contentShape(Rectangle())
            .onTapGesture { browser.navigate(to: path) }
    }
}

/// Recursively rendered tree rows. Flat rendering: a row renders its children
/// below itself whenever its path is in `tree.expanded`.
struct FolderTreeNodes: View {
    let folders: [Entry]
    let depth: Int
    @ObservedObject var tree: FolderTreeModel
    @ObservedObject var browser: BrowserModel
    @ObservedObject var bookmarks: BookmarkStore
    let channel: LibIMobileChannel?

    var body: some View {
        ForEach(folders) { folder in
            FolderTreeRow(entry: folder, depth: depth, tree: tree, browser: browser,
                          bookmarks: bookmarks, channel: channel)
        }
    }
}

struct FolderTreeRow: View {
    let entry: Entry
    let depth: Int
    @ObservedObject var tree: FolderTreeModel
    @ObservedObject var browser: BrowserModel
    @ObservedObject var bookmarks: BookmarkStore
    let channel: LibIMobileChannel?

    private var isExpanded: Bool { tree.expanded.contains(entry.path) }
    private var isCurrent: Bool { entry.path == browser.path }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button {
                    tree.toggle(entry.path, channel: channel)
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.plain)
                Image(systemName: "folder.fill")
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary.opacity(0.7))
                    .font(.callout)
                Text(entry.name)
                    .font(.callout)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, CGFloat(depth) * 14)
            .contentShape(Rectangle())
            .onTapGesture { browser.navigate(to: entry.path) }
            .contextMenu {
                Button("Open", systemImage: "folder") { browser.navigate(to: entry.path) }
                Button("Expand", systemImage: "chevron.down") {
                    tree.toggle(entry.path, channel: channel)
                }
                Button("Bookmark", systemImage: "bookmark.fill") {
                    bookmarks.toggle(entry.path)
                }
            }

            if isExpanded {
                if let children = tree.children(of: entry.path) {
                        FolderTreeNodes(
                            folders: children,
                            depth: depth + 1,
                            tree: tree,
                            browser: browser,
                            bookmarks: bookmarks,
                            channel: channel
                        )
                } else {
                    HStack {
                        ProgressView().controlSize(.mini)
                        Text(" ").font(.caption)
                    }
                    .padding(.leading, CGFloat(depth + 1) * 14 + 18)
                }
            }
        }
    }
}

struct FileListView: View {
    @ObservedObject var browser: BrowserModel
    @ObservedObject var bookmarks: BookmarkStore

    var body: some View {
        List(browser.entries) { entry in
            // Browse mode: single-line rows (v1 look). Search mode: two-line
            // rows, because the containing folder is the extra information
            // that matters there.
            Group {
                if browser.isSearchActive {
                    HStack(spacing: 8) {
                        Image(systemName: entry.kind == .directory ? "folder.fill" : "doc")
                            .foregroundStyle(entry.kind == .directory ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                            Text("in \(browser.relativeDirectory(of: entry))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: entry.kind == .directory ? "folder.fill" : "doc")
                            .foregroundStyle(entry.kind == .directory ? Color.accentColor : .secondary)
                        Text(entry.name)
                        Spacer()
                        if entry.kind == .file {
                            Text(ByteCountFormatter.string(fromByteCount: entry.size ?? 0))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(Self.dateText(entry.modifiedAt))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.vertical, 1)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                browser.open(entry)
            }
            .contextMenu {
                if entry.kind == .directory {
                    Button(
                        bookmarks.isBookmarked(entry.path) ? "Remove from Bookmarks" : "Add to Bookmarks",
                        systemImage: bookmarks.isBookmarked(entry.path) ? "bookmark.slash" : "bookmark"
                    ) {
                        bookmarks.toggle(entry.path)
                    }
                    Button("Open", systemImage: "folder") { browser.open(entry) }
                }
            }
        }
        .listStyle(.inset)
        // Guarantees the last row scrolls fully clear of the divider/status bar,
        // even at the very end of momentum scrolling.
        .contentMargins(.bottom, 10, for: .scrollContent)
        .overlay {
            if browser.entries.isEmpty && !browser.isSearchActive {
                ContentUnavailableView("Empty folder",
                                       systemImage: "folder",
                                       description: Text("Nothing in \(browser.path)"))
            }
        }
    }

    static func dateText(_ date: Date?) -> String {
        guard let date else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
