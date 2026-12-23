import Foundation

/// In-memory `FileChannel` with the same semantics as the device adapter.
/// Used by all unit tests of engine/UI-adjacent logic and by SwiftUI previews
/// (ADR-4). State never touches the network or C.
public actor InMemoryChannel: FileChannel {
    private var files: [String: Data] = [:]
    private var directories: Set<String> = ["/"]
    private var modified: [String: Date] = [:]
    public var model: String?
    public var freeBytes: Int64?

    /// Test convenience: set free space after init.
    public func setFreeBytes(_ bytes: Int64?) { freeBytes = bytes }

    public init(model: String? = "InMemory iPhone", freeBytes: Int64? = nil) {
        self.model = model
        self.freeBytes = freeBytes
    }

    // MARK: Test/preview seeding

    public func seedFile(_ path: String, data: Data, modifiedAt: Date? = nil) {
        let p = normalize(path)
        seedParentHierarchy(of: p)
        files[p] = data
        modified[p] = modifiedAt
    }

    public func seedDirectory(_ path: String) {
        let p = normalize(path)
        seedParentHierarchy(of: p)
        directories.insert(p)
    }

    private func seedParentHierarchy(of path: String) {
        var dir = (path as NSString).deletingLastPathComponent
        while dir.count > 1 {
            if directories.contains(dir) { break }
            directories.insert(dir)
            dir = (dir as NSString).deletingLastPathComponent
        }
    }

    // MARK: Path helpers

    private func normalize(_ path: String) -> String {
        var p = path
        if !p.hasPrefix("/") { p = "/" + p }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    private func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    private func children(of dir: String) -> [String] {
        let prefix = dir == "/" ? "/" : dir + "/"
        var names = Set<String>()
        for d in directories where d != dir && d.hasPrefix(prefix) {
            let rest = d.dropFirst(prefix.count)
            if !rest.contains("/") { names.insert(String(rest)) }
        }
        for f in files.keys where f.hasPrefix(prefix) {
            let rest = f.dropFirst(prefix.count)
            if !rest.contains("/") { names.insert(String(rest)) }
        }
        return names.sorted()
    }

    // MARK: FileChannel

    public func list(_ path: String) throws -> [Entry] {
        let p = normalize(path)
        guard directories.contains(p) else {
            if files[p] != nil { throw DeviceFileError.notADirectory }
            throw DeviceFileError.notFound
        }
        let prefix = p == "/" ? "/" : p + "/"
        return children(of: p).map { name in
            let full = prefix + name
            if directories.contains(full) {
                return Entry(path: full, name: name, kind: .directory, size: nil,
                             modifiedAt: modified[full] ?? modified[p])
            }
            return Entry(path: full, name: name, kind: .file,
                         size: Int64(files[full]?.count ?? 0),
                         modifiedAt: modified[full] ?? modified[p])
        }
    }

    public func info(_ path: String) throws -> EntryInfo {
        let p = normalize(path)
        if let data = files[p] {
            return EntryInfo(path: p, kind: .file, size: Int64(data.count),
                             modifiedAt: modified[p])
        }
        if directories.contains(p) {
            return EntryInfo(path: p, kind: .directory, size: nil, modifiedAt: modified[p])
        }
        throw DeviceFileError.notFound
    }

    public func read(_ path: String, chunkSize: Int) -> AsyncThrowingStream<Data, Error> {
        let p = normalize(path)
        if directories.contains(p) { return Self.failed(.isDirectory) }
        guard let data = files[p] else { return Self.failed(.notFound) }
        return Self.chunked(data, chunkSize: max(1, chunkSize))
    }

    public func write(_ path: String, contents: AsyncThrowingStream<Data, Error>) async throws {
        let p = normalize(path)
        guard !directories.contains(p) else { throw DeviceFileError.isDirectory }
        guard directories.contains(parent(of: p)) else { throw DeviceFileError.notFound }
        var buffer = Data()
        do {
            for try await chunk in contents { buffer.append(chunk) }
        } catch let error as DeviceFileError {
            throw error
        } catch {
            throw DeviceFileError.io("source stream failed: \(error)")
        }
        if let free = freeBytes, Int64(buffer.count) > free {
            throw DeviceFileError.noSpaceLeft
        }
        files[p] = buffer
        modified[p] = Date()
        if let free = freeBytes { freeBytes = free - Int64(buffer.count) }
    }

    /// Device semantics: AFC MakeDir creates intermediate directories
    /// (`mkdir -p`); it fails only when the target already exists.
    public func makeDirectory(_ path: String) throws {
        let p = normalize(path)
        guard !directories.contains(p), files[p] == nil else {
            throw DeviceFileError.alreadyExists
        }
        var missing: [String] = []
        var dir = parent(of: p)
        while dir.count > 1 && !directories.contains(dir) {
            missing.append(dir)
            dir = parent(of: dir)
        }
        for component in missing.reversed() {
            directories.insert(component)
            modified[component] = Date()
        }
        directories.insert(p)
        modified[p] = Date()
    }

    public func remove(_ path: String) throws {
        let p = normalize(path)
        if files.removeValue(forKey: p) != nil {
            modified[p] = nil
            return
        }
        if directories.contains(p) {
            let prefix = p + "/"
            let hasChildren = directories.contains { $0 != p && $0.hasPrefix(prefix) }
                || files.keys.contains { $0.hasPrefix(prefix) }
            if hasChildren { throw DeviceFileError.directoryNotEmpty }
            directories.remove(p)
            modified[p] = nil
            return
        }
        throw DeviceFileError.notFound
    }

    public func rename(_ from: String, to: String) throws {
        let f = normalize(from), t = normalize(to)
        if let data = files.removeValue(forKey: f) {
            guard files[t] == nil, !directories.contains(t) else {
                files[f] = data
                throw DeviceFileError.alreadyExists
            }
            files[t] = data
            if let m = modified.removeValue(forKey: f) { modified[t] = m }
            return
        }
        if directories.contains(f) {
            guard !directories.contains(t), files[t] == nil else {
                throw DeviceFileError.alreadyExists
            }
            let prefix = f + "/"
            let movedDirs = directories.filter { $0 == f || $0.hasPrefix(prefix) }
            for d in movedDirs {
                directories.remove(d)
                directories.insert(t + d.dropFirst(f.count))
            }
            let movedFiles = files.filter { $0.key.hasPrefix(prefix) }
            for (k, v) in movedFiles {
                files.removeValue(forKey: k)
                files[t + k.dropFirst(f.count)] = v
            }
            let movedTimes = modified.filter { $0.key.hasPrefix(prefix) }
            for (k, m) in movedTimes {
                modified.removeValue(forKey: k)
                modified[t + k.dropFirst(f.count)] = m
            }
            modified[t] = Date()
            return
        }
        throw DeviceFileError.notFound
    }

    public func deviceInfo() -> DeviceInfo {
        DeviceInfo(model: model, totalBytes: nil, freeBytes: freeBytes, blockSize: 4096)
    }

    // MARK: Stream builders (nonisolated)

    private static func failed(_ error: DeviceFileError) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish(throwing: error) }
    }

    private static func chunked(_ data: Data, chunkSize: Int) -> AsyncThrowingStream<Data, Error> {
        // Note: we deliberately do not pattern-match the yield result here —
        // matching YieldResult inside actor-isolated code mis-resolves against
        // _ErrorCodeProtocol in this toolchain. A cancelled consumer just drops
        // yields, which is fine for a pure-data stream.
        AsyncThrowingStream { continuation in
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                let chunk = Data(data[offset..<end])
                let _ = continuation.yield(with: .success(chunk))
                offset = end
            }
            continuation.finish()
        }
    }
}
