import Foundation
import FileChannel

/// Expansion state for the sidebar shortcut tree: each shortcut (Photos,
/// Downloads, …) expands into its folder's subfolders, lazily loaded
/// (Phase 4.0 dogfooding feedback #1/#5 — reverted the raw full-structure
/// tree; the shortcuts ARE the tree).
@MainActor
final class FolderTreeModel: ObservableObject {
    /// Paths currently expanded in the sidebar.
    @Published var expanded: Set<String> = []
    /// Loaded children per directory path. `nil` = not loaded yet;
    /// empty array = loaded and empty.
    @Published private(set) var childrenCache: [String: [Entry]] = [:]

    func children(of path: String) -> [Entry]? {
        childrenCache[path]
    }

    func toggle(_ path: String, channel: LibIMobileChannel?) {
        if expanded.contains(path) {
            expanded.remove(path)
            return
        }
        expanded.insert(path)
        Task { await ensureChildren(of: path, using: channel) }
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
