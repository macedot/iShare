import Foundation
import FileChannel

// MARK: - Handle

/// Live token for one enqueued transfer. `cancel()` is safe from any context;
/// `finish()` never throws — per-item failures live in the returned Transfer.
public final class TransferHandle: Sendable {
    public let id: TransferID
    private let queue: TransferQueue

    init(id: TransferID, queue: TransferQueue) {
        self.id = id
        self.queue = queue
    }

    /// Stops the running item (temp files removed) and drops queued items.
    public func cancel() {
        Task { await self.queue.cancelBatch(self.id) }
    }

    /// Suspends until the transfer reaches a terminal phase.
    public func finish() async -> Transfer {
        await queue.waitForFinish(self.id)
    }
}

// MARK: - Engine (public surface)

/// Fire-and-forget file operations between the device and the Mac. One op call
/// enqueues one Transfer; work runs serially on an internal queue (the device
/// allows one session at a time). This class holds no SwiftUI types — the app
/// adapts `updates()`/`snapshot()` into its own observable state.
public final class TransferEngine: @unchecked Sendable {
    let provider: @Sendable (Root) async throws -> (any FileChannel)?
    let macFS: any MacFileSystem
    // lazy: the queue needs a reference back to the engine.
    lazy var queue: TransferQueue = TransferQueue(engine: self)

    public init(
        channelProvider: @escaping @Sendable (Root) async throws -> (any FileChannel)?,
        macFileSystem: any MacFileSystem = LocalMacFileSystem()
    ) {
        self.provider = channelProvider
        self.macFS = macFileSystem
    }

    /// Device → Mac. Paths may be files or folders (folders copied recursively).
    public func download(
        _ paths: [String], from root: Root, to directory: URL,
        policy: ConflictPolicy? = nil
    ) -> TransferHandle {
        submit(
            kind: .download,
            label: label("Download", paths.count, "to \(directory.lastPathComponent)"),
            policy: policy,
            items: paths.map { TransferItem(source: $0, destination: directory.appendingPathComponent(URL(fileURLWithPath: $0).lastPathComponent).path) },
            work: paths.map { .download(root: root, path: $0, destDir: directory) }
        )
    }

    /// Mac → device. URLs may be files or folders (folders copied recursively).
    public func upload(
        _ urls: [URL], to root: Root, path folder: String,
        policy: ConflictPolicy? = nil
    ) -> TransferHandle {
        submit(
            kind: .upload,
            label: label("Upload", urls.count, "to \(folder)"),
            policy: policy,
            items: urls.map { TransferItem(source: $0.lastPathComponent, destination: folder) },
            work: urls.map { .upload(root: root, folder: folder, srcURL: $0) }
        )
    }

    /// Device → device (same or different roots). Sources are kept.
    public func copy(
        _ paths: [String], from source: DeviceLocation, to destination: DeviceLocation,
        policy: ConflictPolicy? = nil
    ) -> TransferHandle {
        submit(
            kind: .copy,
            label: label("Copy", paths.count, "to \(destination.path)"),
            policy: policy,
            items: paths.map { TransferItem(source: $0, destination: destination.path) },
            work: paths.map { .copyDevice(srcRoot: source.root, srcPath: $0, dstRoot: destination.root, dstFolder: destination.path) }
        )
    }

    /// Same root: atomic rename. Cross root: copy + delete composite.
    /// A folder into its own descendant is rejected before any I/O.
    public func move(
        _ paths: [String], from source: DeviceLocation, to destination: DeviceLocation,
        policy: ConflictPolicy? = nil
    ) -> TransferHandle {
        submit(
            kind: .move,
            label: label("Move", paths.count, "to \(destination.path)"),
            policy: policy,
            items: paths.map { TransferItem(source: $0, destination: destination.path) },
            work: paths.map {
                source.root == destination.root
                    ? .moveSameRoot(root: source.root, fromPath: $0, toFolder: destination.path)
                    : .moveCrossRoot(srcRoot: source.root, srcPath: $0, dstRoot: destination.root, dstFolder: destination.path)
            }
        )
    }

    /// Files or folders (recursive). Confirmation is the caller's job.
    /// Missing paths count as done (already gone).
    public func delete(_ paths: [String], in root: Root) -> TransferHandle {
        submit(
            kind: .delete,
            label: label("Delete", paths.count, ""),
            policy: .overwrite,
            items: paths.map { TransferItem(source: $0, destination: nil) },
            work: paths.map { .delete(root: root, path: $0) }
        )
    }

    /// Inline rename; `newName` is a file name, not a path.
    public func rename(
        _ path: String, in root: Root, to newName: String,
        policy: ConflictPolicy? = nil
    ) -> TransferHandle {
        submit(
            kind: .rename,
            label: "Rename \(URL(fileURLWithPath: path).lastPathComponent)",
            policy: policy,
            items: [TransferItem(source: path, destination: newName)],
            work: [.rename(root: root, path: path, newName: newName)]
        )
    }

    /// Creates `folder/name`; on collision always auto-suffixes ("name folder 2").
    public func createFolder(
        in root: Root, at folder: String, name: String
    ) -> TransferHandle {
        submit(
            kind: .createFolder,
            label: "New folder \(name)",
            policy: .keepBoth,
            items: [TransferItem(source: name, destination: folder)],
            work: [.newFolder(root: root, folder: folder, name: name)]
        )
    }

    public func cancel(_ id: TransferID) { Task { await self.queue.cancelBatch(id) } }
    public func cancelAll() { Task { await self.queue.cancelAll() } }

    /// Newest-wins snapshot stream; subscribe once per UI surface.
    public func updates() -> AsyncStream<[Transfer]> { queue.updates() }
    public func snapshot() async -> [Transfer] { await queue.board() }

    private func label(_ verb: String, _ count: Int, _ suffix: String) -> String {
        let items = count == 1 ? "1 item" : "\(count) items"
        return suffix.isEmpty ? "\(verb) \(items)" : "\(verb) \(items) \(suffix)"
    }

    /// Builds the job synchronously (so ops stay non-async) and hands it to the
    /// queue actor.
    private func submit(
        kind: TransferKind, label: String, policy: ConflictPolicy?,
        items: [TransferItem], work: [Work]
    ) -> TransferHandle {
        let job = Job(
            transfer: Transfer(kind: kind, label: label, items: items),
            work: work,
            policy: policy ?? .keepBoth
        )
        let handle = TransferHandle(id: job.transfer.id, queue: queue)
        Task { await self.queue.submit(job) }
        return handle
    }
}

// MARK: - Internal work description

enum Work: Sendable {
    case download(root: Root, path: String, destDir: URL)
    case upload(root: Root, folder: String, srcURL: URL)
    case copyDevice(srcRoot: Root, srcPath: String, dstRoot: Root, dstFolder: String)
    case moveSameRoot(root: Root, fromPath: String, toFolder: String)
    case moveCrossRoot(srcRoot: Root, srcPath: String, dstRoot: Root, dstFolder: String)
    case delete(root: Root, path: String)
    case rename(root: Root, path: String, newName: String)
    case newFolder(root: Root, folder: String, name: String)
}

// MARK: - Queue (internal actor)

actor TransferQueue {
    unowned let engine: TransferEngine
    var jobs: [Job] = []
    var current: Job?
    var continuations: [UUID: AsyncStream<[Transfer]>.Continuation] = [:]
    var finishers: [TransferID: CheckedContinuation<Transfer, Never>] = [:]
    var finishedBoard: [Transfer] = []   // most recent first, capped
    /// Progress throttling state, keyed by item id.
    var lastEmits: [UUID: (date: Date, bytes: Int64)] = [:]

    init(engine: TransferEngine) { self.engine = engine }

    // ---- Public surface ----

    nonisolated func updates() -> AsyncStream<[Transfer]> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            Task { await self.subscribe(continuation) }
        }
    }

    func subscribe(_ continuation: AsyncStream<[Transfer]>.Continuation) {
        let id = UUID()
        continuations[id] = continuation
        continuation.yield(board())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
    }

    func unsubscribe(_ id: UUID) { continuations[id] = nil }

    /// Takes ownership of an already-built job and starts the pump if idle.
    func submit(_ job: Job) {
        jobs.append(job)
        emit()
        pump()
    }

    func cancelBatch(_ id: TransferID) {
        if let running = current, running.transfer.id == id { running.cancelRequested = true }
        for (index, job) in jobs.enumerated() where job.transfer.id == id {
            jobs.remove(at: index)
            for i in job.transfer.items.indices { job.transfer.items[i].phase = .cancelled }
            job.transfer.phase = .cancelled
            finish(job)
        }
        emit()
    }

    func cancelAll() {
        if let running = current { running.cancelRequested = true }
        for job in jobs {
            for i in job.transfer.items.indices { job.transfer.items[i].phase = .cancelled }
            job.transfer.phase = .cancelled
            finish(job)
        }
        jobs.removeAll()
        emit()
    }

    func waitForFinish(_ id: TransferID) async -> Transfer {
        if let done = finishedBoard.first(where: { $0.id == id }) { return done }
        return await withCheckedContinuation { finishers[id] = $0 }
    }

    // ---- Internals ----

    func pump() {
        guard current == nil, !jobs.isEmpty else { return }
        let job = jobs.removeFirst()
        current = job
        job.transfer.startedAt = Date()
        job.transfer.phase = .running
        emit()
        Task { await self.run(job) }
    }

    func run(_ job: Job) async {
        // Batch-level disk-space pre-check: download → Mac side, upload → device.
        if let shortfall = await spaceShortfall(job) {
            failAll(job, .insufficientSpace(required: shortfall.required, available: shortfall.available))
            finalize(job)
            return
        }
        for index in job.transfer.items.indices {
            if job.cancelRequested { job.transfer.items[index].phase = .cancelled; continue }
            await runItem(job, index)
            emit()
        }
        finalize(job)
    }

    func finalize(_ job: Job) {
        if job.cancelRequested {
            job.transfer.phase = .cancelled
        } else if case .failed = job.transfer.items.first(where: { if case .failed = $0.phase { return true }; return false })?.phase ?? .done {
            job.transfer.phase = .failed
        } else {
            job.transfer.phase = .finished
        }
        current = nil
        finish(job)
        emit()
        pump()
    }

    func finish(_ job: Job) {
        finishedBoard.insert(job.transfer, at: 0)
        if finishedBoard.count > 20 { finishedBoard.removeLast(finishedBoard.count - 20) }
        finishers.removeValue(forKey: job.transfer.id)?.resume(returning: job.transfer)
    }

    func failAll(_ job: Job, _ failure: TransferFailure) {
        job.transfer.error = failure
        for i in job.transfer.items.indices {
            if job.transfer.items[i].phase == .queued || job.transfer.items[i].phase == .running {
                job.transfer.items[i].phase = .failed(failure)
            }
        }
    }

    /// Returns (required, available) when the whole batch cannot fit.
    func spaceShortfall(_ job: Job) async -> (required: Int64, available: Int64)? {
        do {
            switch job.work.first {
            case .download(_, _, let destDir):
                let required = try await walkTotalBytes(job: job)
                guard required > 0 else { return nil }
                let available = try engine.macFS.freeSpace(at: destDir)
                return required > available ? (required, available) : nil
            case .upload(let root, _, _):
                let required = try await walkTotalBytes(job: job)
                guard required > 0 else { return nil }
                let channel = try await channel(root)
                let info = try await channel.deviceInfo()
                // Unknown free space → no pre-check; mid-stream noSpaceLeft still applies.
                guard let available = info.freeBytes else { return nil }
                return required > available ? (required, available) : nil
            default:
                return nil
            }
        } catch let failure as TransferFailure {
            job.transfer.error = failure
            return nil   // pre-flight channel errors surface per item instead
        } catch {
            return nil
        }
    }

    /// Sum of all source sizes for byte-carrying batches (device and Mac walks).
    func walkTotalBytes(job: Job) async throws -> Int64 {
        var total: Int64 = 0
        for (index, work) in job.work.enumerated() {
            switch work {
            case .download(let root, let path, _):
                total += try await deviceTreeSize(root: root, path: path)
            case .upload(_, _, let srcURL):
                total += try localTreeSize(srcURL)
            case .copyDevice(let srcRoot, let srcPath, _, _):
                total += try await deviceTreeSize(root: srcRoot, path: srcPath)
            case .moveCrossRoot(let srcRoot, let srcPath, _, _):
                total += try await deviceTreeSize(root: srcRoot, path: srcPath)
            default: break
            }
            job.transfer.items[index].progress.bytesTotal = 0
        }
        return total
    }

    func deviceTreeSize(root: Root, path: String) async throws -> Int64 {
        let channel = try await channel(root)
        return try await deviceTreeSize(channel: channel, path: path)
    }

    func deviceTreeSize(channel: any FileChannel, path: String) async throws -> Int64 {
        let info = try await channel.info(path)
        if info.kind == .file { return info.size ?? 0 }
        var total: Int64 = 0
        for entry in try await channel.list(path) {
            total += try await deviceTreeSize(channel: channel, path: joining(path, entry.name))
        }
        return total
    }

    func localTreeSize(_ url: URL) throws -> Int64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return try engine.macFS.fileSize(at: url) }
        var total: Int64 = 0
        let enumerator: FileManager.DirectoryEnumerator? =
            FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        while let file = enumerator?.nextObject() as? URL {
            total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        }
        return total
    }

    // ---- Board ----

    func board() -> [Transfer] {
        var board: [Transfer] = []
        if let running = current { board.append(running.transfer) }
        board.append(contentsOf: jobs.map(\.transfer))
        board.append(contentsOf: finishedBoard)
        return board
    }

    func emit() {
        let board = board()
        for continuation in continuations.values { continuation.yield(board) }
    }
}

// MARK: - Job & speed sampling

final class Job: @unchecked Sendable {
    var transfer: Transfer
    let work: [Work]
    let policy: ConflictPolicy
    var cancelRequested = false

    init(transfer: Transfer, work: [Work], policy: ConflictPolicy) {
        self.transfer = transfer
        self.work = work
        self.policy = policy
    }
}

/// Rolling throughput over the last few samples.
struct SpeedSampler {
    private var samples: [(date: Date, bytes: Int64)] = []

    mutating func record(_ bytes: Int64, at date: Date = Date()) {
        samples.append((date, bytes))
        if samples.count > 6 { samples.removeFirst(samples.count - 6) }
    }

    var bytesPerSecond: Double {
        guard let first = samples.first, let last = samples.last, samples.count >= 2 else { return 0 }
        let dt = last.date.timeIntervalSince(first.date)
        guard dt > 0.05 else { return 0 }
        return Double(last.bytes - first.bytes) / dt
    }
}
