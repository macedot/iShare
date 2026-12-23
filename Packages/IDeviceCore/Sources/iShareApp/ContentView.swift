import SwiftUI
import FileChannel

struct ContentView: View {
    @ObservedObject var controllers: AppControllers
    // AppControllers itself never publishes (its refs are `let`), so every view
    // that renders live state must observe the store/browser directly —
    // otherwise the status bar freezes at its launch snapshot.
    @ObservedObject var store: DeviceStore
    @ObservedObject var browser: BrowserModel

    private var bookmarks: BookmarkStore { controllers.bookmarks }

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store, browser: browser, bookmarks: bookmarks)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            // Status bar is a layout child (not a safeAreaInset overlay) so it can
            // never cover the last list row — Phase 4.0 dogfooding fix.
            VStack(spacing: 0) {
                detailContent
                    // Must always expand: with fixed-height children (ProgressView /
                    // ContentUnavailableView during search) the VStack would hug
                    // content and center, dragging the status bar mid-screen.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                statusBar
            }
            .navigationTitle(title)
            .toolbar { toolbarItems }
            .searchable(
                text: Binding(
                    get: { controllers.browser.query },
                    set: { controllers.browser.query = $0 }),
                placement: .toolbar,
                prompt: Text("Search in current folder")
            )
        }
        .onAppear {
            controllers.start()
            Task { await browser.updateResults(using: store) }
        }
        .onChange(of: store.state) { _, _ in
            Task { await browser.updateResults(using: store) }
        }
        .onChange(of: browser.root) { _, _ in
            Task { await browser.updateResults(using: store) }
        }
        .onChange(of: browser.path) { _, _ in
            Task { await browser.updateResults(using: store) }
        }
        .onChange(of: browser.query) { _, _ in
            Task { await browser.updateResults(using: store) }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        if let errorText = browser.errorText {
            ContentUnavailableView("Can't open this folder",
                                   systemImage: "exclamationmark.triangle",
                                   description: Text(errorText))
        } else if browser.isLoading && browser.entries.isEmpty {
            ProgressView(browser.isSearchActive
                         ? "Searching…"
                         : (browser.root == .media ? "Reading device…" : "Opening app…"))
        } else if browser.isSearchActive && browser.searchFinished && browser.entries.isEmpty {
            ContentUnavailableView.search(text: browser.query)
        } else {
            FileListView(browser: browser, bookmarks: bookmarks)
        }
    }

    private var title: String {
        if browser.isSearchActive { return "Search: \(browser.query)" }
        if browser.root != .media { return browser.rootName ?? "App" }
        return browser.path == "/" ? (store.deviceName ?? "Device") : (browser.path as NSString).lastPathComponent
    }

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                browser.goBack()
            } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!browser.canGoBack)
            .keyboardShortcut("[", modifiers: .command)
            .help("Back (⌘[)")
        }
        ToolbarItem(placement: .navigation) {
            Button {
                browser.goForward()
            } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!browser.canGoForward)
            .keyboardShortcut("]", modifiers: .command)
            .help("Forward (⌘])")
        }
        ToolbarItem(placement: .navigation) {
            Button {
                browser.goUp(root: browser.root)
            } label: {
                Image(systemName: "chevron.up")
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
            Picker("Sort", selection: Binding(
                get: { browser.sortKey },
                set: { browser.sortKey = $0 })) {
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

    /// Plain shortcuts only — no tree, no expansion (user feedback).
    /// All Files (the root) sits first, right next to the device name.
    private let shortcuts: [(label: String, path: String, icon: String)] = [
        ("All Files", "/", "folder"),
        ("Photos", "/DCIM", "photo.on.rectangle"),
        ("Downloads", "/Downloads", "arrow.down.circle"),
        ("Recordings", "/Recordings", "waveform"),
        ("Books", "/Books", "book"),
    ]

    var body: some View {
        List {
            // Everything for a device lives under its own name, because there
            // can be more than one device (feedback #5).
            Section(store.devices.isEmpty ? "Device" : (store.deviceName ?? store.devices[0])) {
                if store.devices.isEmpty {
                    Text("No device connected — plug in your iPhone").foregroundStyle(.secondary)
                } else {
                    ForEach(shortcuts, id: \.path) { shortcut in
                        Label(shortcut.label, systemImage: shortcut.icon)
                            .contentShape(Rectangle())
                            .onTapGesture { browser.navigate(to: shortcut.path) }
                    }
                    Text("Apps")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if store.appsLoading {
                        HStack { ProgressView().controlSize(.mini); Text(" ").font(.caption) }
                    } else if store.apps.isEmpty {
                        Text("No File-Sharing apps installed")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(store.apps) { app in
                            Label(app.name, systemImage: "square.grid.2x2")
                                .lineLimit(1)
                                .contentShape(Rectangle())
                                .onTapGesture { browser.openApp(app) }
                                .contextMenu {
                                    Button("Open", systemImage: "folder") { browser.openApp(app) }
                                }
                        }
                    }
                }
            }
            Section("Bookmarks") {
                if bookmarks.paths.isEmpty {
                    Text("Bookmark folders with ⌘D or the bookmark button")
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
                        } else {
                            // Visible open control: double-click on macOS List rows
                            // is unreliable, so every folder gets an explicit one.
                            Button {
                                browser.open(entry)
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Open folder")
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

    private func subtitle(for entry: Entry) -> String {
        if browser.isSearchActive {
            return "in \(browser.relativeDirectory(of: entry))"
        }
        return ""
    }

    static func dateText(_ date: Date?) -> String {
        guard let date else { return "" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
