import SwiftUI
import FileChannel

struct ContentView: View {
    @StateObject private var store = DeviceStore()
    @StateObject private var browser = BrowserModel()

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store, browser: browser)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            detail
                .searchable(
                    text: $browser.query,
                    placement: .toolbar,
                    prompt: Text("Search in current folder")
                )
        }
        .safeAreaInset(edge: .bottom) { statusBar }
        .onAppear {
            store.start()
            Task { await browser.updateResults(using: store.channel) }
        }
        .onChange(of: store.state) { _, newState in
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
    private var detail: some View {
        VStack(spacing: 0) {
            if let errorText = browser.errorText {
                ContentUnavailableView("Can't open this folder",
                                       systemImage: "exclamationmark.triangle",
                                       description: Text(errorText))
            } else if browser.isLoading && browser.entries.isEmpty {
                ProgressView(browser.isSearchActive ? "Searching…" : "Reading device…")
            } else if browser.isSearchActive && browser.searchFinished && browser.entries.isEmpty {
                ContentUnavailableView.search(text: browser.query)
            } else {
                FileListView(browser: browser, channel: store.channel)
            }
        }
        .navigationTitle(title)
        .toolbar { backButton }
    }

    private var title: String {
        if browser.isSearchActive { return "Search: \(browser.query)" }
        return browser.path == "/" ? (store.deviceName ?? "Device") : (browser.path as NSString).lastPathComponent
    }

    @ToolbarContentBuilder
    private var backButton: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                browser.goUp()
            } label: {
                Image(systemName: "chevron.backward")
            }
            .disabled(browser.path == "/" || store.channel == nil)
            .help("Up one level")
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
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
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

struct FileListView: View {
    @ObservedObject var browser: BrowserModel
    let channel: LibIMobileChannel?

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
