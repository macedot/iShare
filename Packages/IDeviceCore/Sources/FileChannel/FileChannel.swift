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

public struct SearchOptions: Sendable {
    /// Hard cap on yielded results; the walk stops early once reached.
    public var maxResults: Int
    public var includeDirectories: Bool

    public init(maxResults: Int = 500, includeDirectories: Bool = true) {
        self.maxResults = maxResults
        self.includeDirectories = includeDirectories
    }
}

public extension FileChannel {
    static var defaultReadChunkSize: Int { 512 * 1024 }

    func read(_ path: String) async -> AsyncThrowingStream<Data, Error> {
        await read(path, chunkSize: Self.defaultReadChunkSize)
    }

    /// Recursively searches `path` for entries whose name contains `query`
    /// (case-insensitive, localized). Breadth-first, so shallower matches arrive
    /// first. Unreadable folders are skipped; the stream finishes when the tree
    /// is exhausted, `maxResults` is reached, or the consuming task is cancelled.
    /// Default implementation walks `list(_:)`, so every adapter provides search.
    func search(
        from path: String,
        query: String,
        options: SearchOptions = SearchOptions()
    ) -> AsyncThrowingStream<Entry, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var queue: [String] = [path]
                var found = 0
                while !Task.isCancelled {
                    guard let dir = queue.first else { break }
                    queue.removeFirst()
                    guard let entries = try? await list(dir) else { continue }
                    for entry in entries {
                        if Task.isCancelled { break }
                        if (options.includeDirectories || entry.kind == .file),
                           entry.name.localizedStandardContains(query) {
                            let _ = continuation.yield(with: .success(entry))
                            found += 1
                            if found >= options.maxResults {
                                queue.removeAll()
                                break
                            }
                        }
                        if entry.kind == .directory { queue.append(entry.path) }
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
