import SwiftUI

@main
struct IShareApp: App {
    @StateObject private var controllers = AppControllers()

    init() {
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup("iShare") {
            ContentView(
                controllers: controllers,
                store: controllers.store,
                browser: controllers.browser,
                transfers: controllers.transfers)
                .frame(minWidth: 720, minHeight: 460)
                .onAppear { controllers.start() }
                .alert(
                    "Item already exists",
                    isPresented: Binding(
                        get: { controllers.transfers.pendingConflict != nil },
                        set: { if !$0 { controllers.transfers.respond(.keepBoth) } })
                ) {
                    Button("Overwrite") { controllers.transfers.respond(.overwrite) }
                    Button("Keep Both") { controllers.transfers.respond(.keepBoth) }
                    Button("Skip") { controllers.transfers.respond(.skip) }
                    Button("Stop", role: .cancel) { controllers.transfers.respond(.stop) }
                } message: {
                    Text(
                        "“\(controllers.transfers.pendingConflict?.destination.components(separatedBy: "/").last ?? "")” already exists. Choose how to continue."
                    )
                }
        }
        .commands {
            CommandMenu("Bookmarks") {
                Button("Add Current Folder to Bookmarks") {
                    controllers.bookmarks.toggle(controllers.browser.path)
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(controllers.browser.isSearchActive || controllers.store.channel == nil)

                Divider()

                if controllers.bookmarks.paths.isEmpty {
                    Button("No Bookmarks Yet") {}
                        .disabled(true)
                } else {
                    ForEach(controllers.bookmarks.paths, id: \.self) { path in
                        Button(path == "/" ? "Device Root" : (path as NSString).lastPathComponent) {
                            controllers.browser.navigate(to: path)
                        }
                    }
                    Divider()
                    Button("Clear All Bookmarks", role: .destructive) {
                        controllers.bookmarks.clearAll()
                    }
                }
            }
        }
    }
}
