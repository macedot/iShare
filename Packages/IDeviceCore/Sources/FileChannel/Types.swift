import Foundation

public enum EntryKind: Sendable, Hashable {
    case file
    case directory
}

/// One name in a channel listing.
public struct Entry: Sendable, Hashable, Identifiable {
    /// Unique within a listing (full path).
    public var id: String { path }
    /// Full path within the channel's root, e.g. `/DCIM/100APPLE/IMG_0001.HEIC`.
    public var path: String
    /// Last path component.
    public var name: String
    public var kind: EntryKind
    /// `nil` for directories (size is not reported without descending).
    public var size: Int64?
    public var modifiedAt: Date?

    public init(
        path: String, name: String, kind: EntryKind, size: Int64? = nil, modifiedAt: Date? = nil
    ) {
        self.path = path
        self.name = name
        self.kind = kind
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public struct EntryInfo: Sendable, Hashable {
    public var path: String
    public var kind: EntryKind
    public var size: Int64?
    public var modifiedAt: Date?
    public var createdAt: Date?

    public init(
        path: String, kind: EntryKind, size: Int64? = nil, modifiedAt: Date? = nil,
        createdAt: Date? = nil
    ) {
        self.path = path
        self.kind = kind
        self.size = size
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
    }
}

public struct DeviceInfo: Sendable, Hashable {
    public var model: String?
    public var totalBytes: Int64?
    public var freeBytes: Int64?
    public var blockSize: Int64?

    public init(
        model: String? = nil, totalBytes: Int64? = nil, freeBytes: Int64? = nil,
        blockSize: Int64? = nil
    ) {
        self.model = model
        self.totalBytes = totalBytes
        self.freeBytes = freeBytes
        self.blockSize = blockSize
    }
}

/// Typed errors across all device file operations (ADR-5).
/// Adapters map `afc_error_t` / lockdown errors onto these; callers never see C codes.
public enum DeviceFileError: Error, Equatable, Sendable {
    case notFound
    case isDirectory
    case notADirectory
    case directoryNotEmpty
    case permissionDenied
    case alreadyExists
    case noSpaceLeft
    case invalidArgument
    case busy
    case deviceDisconnected
    case untrustedPairing
    /// house_arrest refused a VendContainer for this bundle ID (not installed or
    /// no File Sharing entitlement).
    case appContainerRejected(String)
    case io(String)
}
