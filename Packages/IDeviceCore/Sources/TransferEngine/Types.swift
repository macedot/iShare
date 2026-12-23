import Foundation
import FileChannel

// MARK: - Identity

public struct TransferID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init() { rawValue = UUID() }
    public var description: String { rawValue.uuidString }
}

// MARK: - Policy

public enum ConflictPolicy: Sendable {
    case overwrite
    /// Finder-style: keep the existing target, save the incoming one as
    /// `name (2).ext` (first free suffix).
    case keepBoth
    case skip
    /// Pause the item at the collision and consult the responder once.
    /// With no responder installed, degrades to `.keepBoth`.
    case ask(any ConflictResponder)
}

public protocol ConflictResponder: Sendable {
    /// Called once per collision while the item is paused. Must resume exactly
    /// once. `.stop` cancels the running item and drops the rest of the batch.
    func resolve(_ conflict: TransferConflict) async -> ConflictResolution
}

public enum ConflictResolution: Sendable {
    case overwrite, keepBoth, skip, stop
}

public struct TransferConflict: Sendable {
    public let source: String
    public let destination: String
    public let existingKind: EntryKind
    public let existingSize: Int64?
    public let incomingSize: Int64?

    public init(source: String, destination: String, existingKind: EntryKind,
                existingSize: Int64?, incomingSize: Int64?) {
        self.source = source
        self.destination = destination
        self.existingKind = existingKind
        self.existingSize = existingSize
        self.incomingSize = incomingSize
    }
}

// MARK: - Vocabulary (CONTEXT.md: Transfer, Conflict policy)

public enum TransferKind: Sendable, Hashable {
    case download, upload, copy, move, delete, rename, createFolder
}

public enum TransferFailure: Error, Equatable, Sendable {
    case device(DeviceFileError)
    /// Pre-flight: the batch needs `required` bytes, the destination has `available`.
    case insufficientSpace(required: Int64, available: Int64)
    /// Rejected before any I/O (folder into own descendant, invalid name, …).
    case rejected(String)
    /// Mac-side filesystem error.
    case local(String)
}

public struct TransferProgress: Sendable, Hashable {
    public var bytesDone: Int64 = 0
    public var bytesTotal: Int64?
    public var bytesPerSecond: Double = 0

    public var fraction: Double? {
        guard let total = bytesTotal, total > 0 else { return nil }
        return min(1, Double(bytesDone) / Double(total))
    }
    public init(bytesDone: Int64 = 0, bytesTotal: Int64? = nil, bytesPerSecond: Double = 0) {
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.bytesPerSecond = bytesPerSecond
    }
}

public enum TransferPhase: Sendable, Hashable {
    case queued, running, finished, cancelled, failed
}

public struct TransferItem: Identifiable, Sendable {
    public let id: UUID
    public let source: String
    public var destination: String?
    public var phase: TransferItemPhase
    public var progress: TransferProgress

    public init(id: UUID = UUID(), source: String, destination: String? = nil,
                phase: TransferItemPhase = .queued, progress: TransferProgress = TransferProgress()) {
        self.id = id
        self.source = source
        self.destination = destination
        self.phase = phase
        self.progress = progress
    }
}

public enum TransferItemPhase: Sendable, Equatable {
    case queued, running, done, skipped, cancelled
    case failed(TransferFailure)
}

/// Immutable snapshot of one transfer. Rendered by the popover/status bar and
/// returned by `TransferHandle.finish()`.
public struct Transfer: Identifiable, Sendable {
    public let id: TransferID
    public let kind: TransferKind
    public let label: String
    public var phase: TransferPhase
    public var items: [TransferItem]
    public var bytesPerSecond: Double
    public var startedAt: Date?
    public var error: TransferFailure?

    public var bytesDone: Int64 { items.reduce(0) { $0 + $1.progress.bytesDone } }
    public var bytesTotal: Int64? {
        let totals = items.compactMap(\.progress.bytesTotal)
        return totals.count == items.count ? totals.reduce(0, +) : nil
    }
    public var percent: Double? {
        guard let total = bytesTotal, total > 0 else { return nil }
        return min(1, Double(bytesDone) / Double(total))
    }
    public var isActive: Bool { phase == .queued || phase == .running }
    public var counts: (done: Int, failed: Int, skipped: Int, cancelled: Int) {
        var c = (0, 0, 0, 0)
        for item in items {
            switch item.phase {
            case .done: c.0 += 1
            case .failed: c.1 += 1
            case .skipped: c.2 += 1
            case .cancelled: c.3 += 1
            default: break
            }
        }
        return c
    }

    public init(id: TransferID = TransferID(), kind: TransferKind, label: String,
                phase: TransferPhase = .queued, items: [TransferItem],
                bytesPerSecond: Double = 0, startedAt: Date? = nil, error: TransferFailure? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.phase = phase
        self.items = items
        self.bytesPerSecond = bytesPerSecond
        self.startedAt = startedAt
        self.error = error
    }
}

// MARK: - Locations

/// A folder on one device root — move/copy source or destination.
public struct DeviceLocation: Sendable, Hashable {
    public var root: Root
    public var path: String

    public init(root: Root, path: String) {
        self.root = root
        self.path = path
    }
}

// MARK: - Mac filesystem seam (testable disk behavior)

public protocol MacFileSystem: Sendable {
    func fileExists(at url: URL) -> Bool
    /// Bytes available on the volume containing `url`.
    func freeSpace(at url: URL) throws -> Int64
    func moveItem(at: URL, to: URL) throws
    func removeItem(at: URL) throws
    func createDirectory(at url: URL) throws
    func fileSize(at url: URL) throws -> Int64
}

public struct LocalMacFileSystem: MacFileSystem {
    public init() {}

    public func fileExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func freeSpace(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values.volumeAvailableCapacityForImportantUsage ?? 0
    }

    public func moveItem(at: URL, to: URL) throws {
        try FileManager.default.moveItem(at: at, to: to)
    }

    public func removeItem(at url: URL) throws {
        try FileManager.default.removeItem(at: url)
    }

    public func createDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func fileSize(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }
}
