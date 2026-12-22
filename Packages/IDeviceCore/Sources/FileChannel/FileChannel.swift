import Foundation

/// A top-level file-access window on a device.
public enum Root: Sendable, Hashable {
    /// The device's media sandbox (`com.apple.afc`).
    case media
    /// One app's sandbox container via house_arrest (File-Sharing apps only).
    case app(bundleID: String)

    public var label: String {
        switch self {
        case .media: return "Media"
        case .app(let bundleID): return "app:\(bundleID)"
        }
    }
}

/// All file operations against one open Root (ADR-4 seam 2).
///
/// Semantics both adapters must uphold:
/// - `remove` on a non-empty directory throws `.directoryNotEmpty` (recursion is the
///   TransferEngine's job); on a missing path `.notFound`.
/// - `write` truncates-and-creates (existing content is replaced).
/// - `makeDirectory` creates intermediate directories (device-verified `mkdir -p`);
///   it throws `.alreadyExists` only when the target already exists.
/// - `list` on a file throws `.notADirectory`; missing paths throw `.notFound`.
/// - Paths are absolute within the root; `/` is the root.
public protocol FileChannel: Sendable {
    func list(_ path: String) async throws -> [Entry]
    func info(_ path: String) async throws -> EntryInfo
    /// Streamed read; the stream yields `chunkSize`-sized chunks and finishes when the
    /// file ends. Cancelling consumption closes the underlying connection promptly.
    func read(_ path: String, chunkSize: Int) async -> AsyncThrowingStream<Data, Error>
    /// Streamed write; truncates-and-creates. The source stream's errors surface here.
    func write(_ path: String, contents: AsyncThrowingStream<Data, Error>) async throws
    func makeDirectory(_ path: String) async throws
    func remove(_ path: String) async throws
    func rename(_ from: String, to: String) async throws
    func deviceInfo() async throws -> DeviceInfo
}

public extension FileChannel {
    static var defaultReadChunkSize: Int { 512 * 1024 }

    func read(_ path: String) async -> AsyncThrowingStream<Data, Error> {
        await read(path, chunkSize: Self.defaultReadChunkSize)
    }
}
