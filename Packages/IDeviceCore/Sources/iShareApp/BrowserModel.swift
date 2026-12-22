import SwiftUI
import FileChannel

/// Browse state for one channel (Phase 2: read-only listing).
@MainActor
final class BrowserModel: ObservableObject {
    @Published var path = "/"
    @Published var entries: [Entry] = []
    @Published var isLoading = false
    @Published var errorText: String?

    enum SortKey: String, CaseIterable {
        case name = "Name"
        case size = "Size"
        case modified = "Date Modified"
    }

    @Published var sortKey: SortKey = .name {
        didSet { entries = Self.sorted(entries, by: sortKey) }
    }

    func load(using channel: LibIMobileChannel?) async {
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
            errorText = String(describing: error)
        }
    }

    func open(_ entry: Entry, using channel: LibIMobileChannel?) async {
        guard entry.kind == .directory else { return }
        path = entry.path
        await load(using: channel)
    }

    func goUp(using channel: LibIMobileChannel?) async {
        guard path != "/" else { return }
        path = (path as NSString).deletingLastPathComponent
        if path.isEmpty { path = "/" }
        await load(using: channel)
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
