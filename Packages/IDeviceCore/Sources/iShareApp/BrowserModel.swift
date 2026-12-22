import SwiftUI
import FileChannel

/// Browse state for one channel (Phase 2: read-only listing; Phase 4.0:
/// recursive search from the current path).
@MainActor
final class BrowserModel: ObservableObject {
    @Published var path = "/"
    @Published var query = ""
    /// Navigation history (paths) and the current position in it.
    @Published private(set) var history: [String] = ["/"]
    @Published private(set) var historyIndex = 0
    @Published var entries: [Entry] = []
    @Published var isLoading = false
    @Published var isSearching = false
    /// True when the last search ran to completion (vs superseded).
    @Published var searchFinished = false
    @Published var errorText: String?

    enum SortKey: String, CaseIterable {
        case name = "Name"
        case size = "Size"
        case modified = "Date Modified"
    }

    @Published var sortKey: SortKey = .name

    private var searchTask: Task<Void, Never>?
    private var generation = 0

    var isSearchActive: Bool { !query.isEmpty }

    /// Single entry point driving the content: plain listing when the query is
    /// empty, debounced streaming search otherwise. Call on query, path, or
    /// connection changes.
    func updateResults(using channel: LibIMobileChannel?) async {
        generation += 1
        let current = generation
        searchTask?.cancel()
        guard !query.isEmpty else {
            await listCurrent(using: channel)
            return
        }
        let term = query
        let searchPath = path
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.search(term, from: searchPath, generation: current, using: channel)
        }
    }

    private func listCurrent(using channel: LibIMobileChannel?) async {
        guard let channel else {
            entries = []
            errorText = nil
            return
        }
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            entries = Self.sorted(try await channel.list(path), by: sortKey)
        } catch let error as DeviceFileError {
            entries = []
            errorText = Self.describe(error)
        } catch {
            entries = []
            errorText = String(describing: error)
        }
    }

    private func search(
        _ term: String, from root: String, generation currentGeneration: Int,
        using channel: LibIMobileChannel?
    ) async {
        guard let channel, currentGeneration == generation else { return }
        isLoading = true
        isSearching = true
        searchFinished = false
        entries = []
        errorText = nil
        defer { isLoading = false; isSearching = false }
        do {
            for try await entry in channel.search(from: root, query: term) {
                guard !Task.isCancelled else { return }
                entries.append(entry)
            }
            searchFinished = true
        } catch is CancellationError {
            return // superseded by a newer query/path
        } catch let error as DeviceFileError {
            errorText = Self.describe(error)
        } catch {
            errorText = String(describing: error)
        }
    }

    var canGoBack: Bool { historyIndex > 0 }
    var canGoForward: Bool { historyIndex < history.count - 1 }

    /// Navigate to a folder; records history and clears any active search.
    func navigate(to newPath: String) {
        guard newPath != path else { return }
        history = Array(history[0...historyIndex]) // drop forward entries on branch
        history.append(newPath)
        historyIndex = history.count - 1
        path = newPath
        query = ""
    }

    func goBack() {
        guard canGoBack else { return }
        historyIndex -= 1
        path = history[historyIndex]
        query = ""
    }

    func goForward() {
        guard canGoForward else { return }
        historyIndex += 1
        path = history[historyIndex]
        query = ""
    }

    func open(_ entry: Entry) {
        guard entry.kind == .directory else { return }
        navigate(to: entry.path)
    }

    func goUp() {
        guard path != "/" else { return }
        var parent = (path as NSString).deletingLastPathComponent
        if parent.isEmpty { parent = "/" }
        navigate(to: parent)
    }

    /// Directory portion of a result, relative to the searched path — shown so
    /// search results are distinguishable from plain listings.
    func relativeDirectory(of entry: Entry) -> String {
        let prefix = path == "/" ? "/" : path + "/"
        let relative = entry.path.hasPrefix(prefix) ? String(entry.path.dropFirst(prefix.count)) : entry.path
        let directory = (relative as NSString).deletingLastPathComponent
        return directory.isEmpty ? path : directory
    }

    nonisolated static func sorted(_ entries: [Entry], by key: SortKey) -> [Entry] {
        entries.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind == .directory }
            switch key {
            case .name: return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .size: return (lhs.size ?? -1) > (rhs.size ?? -1)
            case .modified: return (lhs.modifiedAt ?? .distantPast) > (rhs.modifiedAt ?? .distantPast)
            }
        }
    }

    nonisolated static func describe(_ error: DeviceFileError) -> String {
        switch error {
        case .notFound: return "This folder no longer exists on the device."
        case .notADirectory: return "That path is a file, not a folder."
        case .permissionDenied: return "The device denied access to this folder."
        case .deviceDisconnected: return "The device disconnected."
        case .untrustedPairing: return "The device is not trusted yet."
        case .noSpaceLeft: return "Not enough space on the device."
        case .directoryNotEmpty: return "Folder is not empty."
        case .alreadyExists: return "An item with this name already exists."
        case .isDirectory: return "Expected a file, found a folder."
        case .invalidArgument: return "Invalid path."
        case .busy: return "The item is busy on the device."
        case .appContainerRejected(let reason): return "App container unavailable: \(reason)"
        case .io(let message): return "Device error: \(message)"
        }
    }
}
