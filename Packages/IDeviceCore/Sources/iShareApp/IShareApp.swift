import SwiftUI

@main
struct IShareApp: App {
    @StateObject private var store = DeviceStore()
    @StateObject private var browser = BrowserModel()
    @StateObject private var bookmarks = BookmarkStore()
    @StateObject private var tree = FolderTreeModel()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("iShare") {
            ContentView(store: store, browser: browser, bookmarks: bookmarks, tree: tree)
                .frame(minWidth: 720, minHeight: 460)
        }
        .commands {
            CommandMenu("Bookmarks") {
                Button("Add Current Folder to Bookmarks") {
                    bookmarks.toggle(browser.path)
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(browser.isSearchActive || store.channel == nil)

                Divider()

                if bookmarks.paths.isEmpty {
                    Button("No Bookmarks Yet") {}
                        .disabled(true)
                } else {
                    ForEach(bookmarks.paths, id: \.self) { path in
                        Button(path == "/" ? "Device Root" : (path as NSString).lastPathComponent) {
                            browser.navigate(to: path)
                        }
                    }
                    Divider()
                    Button("Clear All Bookmarks", role: .destructive) {
                        bookmarks.clearAll()
                    }
                }
            }
        }
    }
}
