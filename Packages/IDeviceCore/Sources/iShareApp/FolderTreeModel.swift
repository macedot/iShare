import Foundation
import FileChannel

/// Sidebar folder tree state: the device's structure rooted at `/`, lazily
/// loaded, with ancestors of the current path auto-expanded so the current
/// position is always visible (Phase 4.0 dogfooding feedback #1).
@MainActor
final class FolderTreeModel: ObservableObject {
    /// Directories directly under `/` — the visible tree roots.
    @Published var rootFolders: [Entry] = []
    /// Paths currently expanded in the sidebar.
    @Published var expanded: Set<String> = []
    /// Loaded children per directory path. `nil` = not loaded yet;
    /// empty array = loaded and empty.
    @Published private(set) var childrenCache: [String: [Entry]] = [:]

    func children(of path: String) -> [Entry]? {
        childrenCache[path]
    }

    /// Reloads the tree roots (call when a device connects).
    func reloadRoot(using channel: LibIMobileChannel?) async {
        rootFolders = await directories(of: "/", using: channel)
    }

    func toggle(_ path: String, channel: LibIMobileChannel?) {
        if expanded.contains(path) {
            expanded.remove(path)
            return
        }
        expanded.insert(path)
        Task { await ensureChildren(of: path, using: channel) }
    }

    /// Expands every ancestor of `path` and loads their children, so the tree
    /// always shows where the user currently is. Call on navigation.
    func reveal(_ path: String, using channel: LibIMobileChannel?) async {
        var ancestors: [String] = []
        var dir = path
        while dir != "/" {
            ancestors.append(dir)
            dir = (dir as NSString).deletingLastPathComponent
            if dir.isEmpty { dir = "/" }
        }
        ancestors.append("/")
        for ancestor in ancestors.reversed() {
            expanded.insert(ancestor)
            await ensureChildren(of: ancestor, using: channel)
        }
    }

    func ensureChildren(of path: String, using channel: LibIMobileChannel?) async {
        guard childrenCache[path] == nil else { return }
        childrenCache[path] = await directories(of: path, using: channel)
    }

    private func directories(of path: String, using channel: LibIMobileChannel?) async -> [Entry] {
        guard let channel else { return [] }
        return ((try? await channel.list(path)) ?? [])
            .filter { $0.kind == .directory }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
