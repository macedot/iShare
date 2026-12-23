import Foundation
import FileChannel

// Item runners: every per-item operation, executed on the queue actor.
extension TransferQueue {
    /// Channel acquisition goes through the provider every time, so each item
    /// re-checks liveness and self-heals after unplug (DeviceStore reopens).
    func channel(_ root: Root) async throws -> any FileChannel {
        guard let channel = try await engine.provider(root) else {
            throw TransferFailure.device(.deviceDisconnected)
        }
        return channel
    }

    func runItem(_ job: Job, _ index: Int) async {
        job.transfer.items[index].phase = .running
        let work = job.work[index]
        do {
            switch work {
            case .download(let root, let path, let destDir):
                try await runDownload(job, index, root: root, path: path, destDir: destDir)
            case .upload(let root, let folder, let srcURL):
                try await runUpload(job, index, root: root, folder: folder, srcURL: srcURL)
            case .copyDevice(let srcRoot, let srcPath, let dstRoot, let dstFolder):
                try await runCopyDevice(job, index, srcRoot: srcRoot, srcPath: srcPath, dstRoot: dstRoot, dstFolder: dstFolder)
            case .moveSameRoot(let root, let fromPath, let toFolder):
                try await runMoveSameRoot(job, index, root: root, fromPath: fromPath, toFolder: toFolder)
            case .moveCrossRoot(let srcRoot, let srcPath, let dstRoot, let dstFolder):
                try await runMoveCrossRoot(job, index, srcRoot: srcRoot, srcPath: srcPath, dstRoot: dstRoot, dstFolder: dstFolder)
            case .delete(let root, let path):
                try await runDelete(job, index, root: root, path: path)
            case .rename(let root, let path, let newName):
                try await runRename(job, index, root: root, path: path, newName: newName)
            case .newFolder(let root, let folder, let name):
                try await runNewFolder(job, index, root: root, folder: folder, name: name)
            }
        } catch let failure as TransferFailure {
            job.transfer.items[index].phase = .failed(failure)
        } catch is CancellationError {
            job.transfer.items[index].phase = .cancelled
        } catch let error as DeviceFileError {
            job.transfer.items[index].phase = .failed(.device(error))
            // Unplug mid-batch: every queued item will hit the same wall —
            // fail them now instead of burning one round-trip each.
            if error == .deviceDisconnected {
                for i in job.transfer.items.indices where job.transfer.items[i].phase == .queued {
                    job.transfer.items[i].phase = .failed(.device(error))
                }
            }
        } catch {
            job.transfer.items[index].phase = .failed(.local(String(describing: error)))
        }
    }

    // MARK: Download (device → Mac)

    func runDownload(_ job: Job, _ index: Int, root: Root, path: String, destDir: URL) async throws {
        let channel = try await channel(root)
        let name = URL(fileURLWithPath: path).lastPathComponent
        let info = try await channel.info(path)
        if info.kind == .file {
            let finalURL = try await resolveMacCollision(
                job, index, source: path,
                candidate: destDir.appendingPathComponent(name),
                incomingSize: info.size)
            guard let finalURL else { return }   // skipped or stop
            try await pumpDeviceToMac(job, index, channel: channel, path: path, to: finalURL, expectedTotal: info.size ?? 0)
        } else {
            try await downloadDirectory(job, index, channel: channel, path: path, destDir: destDir, name: name)
        }
    }

    private func downloadDirectory(
        _ job: Job, _ index: Int, channel: any FileChannel, path: String, destDir: URL, name: String
    ) async throws {
        // Plan: walk the tree once for the total, then stream each file.
        let plan = try await walkDevice(channel: channel, path: path)
        var total: Int64 = plan.files.reduce(0) { $0 + $1.size }
        if job.transfer.items[index].progress.bytesTotal == nil || job.transfer.items[index].progress.bytesTotal == 0 {
            total = max(total, 1)   // empty folders still complete
            job.transfer.items[index].progress.bytesTotal = total
        }
        let rootDir = try await resolveMacCollision(
            job, index, source: path,
            candidate: destDir.appendingPathComponent(name),
            incomingSize: total)
        guard let rootDir else { return }
        try engine.macFS.createDirectory(at: rootDir)
        for relative in plan.dirs {
            try engine.macFS.createDirectory(at: rootDir.appendingPathComponent(relative))
        }
        for file in plan.files {
            try checkCancelled(job)
            let target = rootDir.appendingPathComponent(file.relative)
            let part = target.deletingLastPathComponent()
                .appendingPathComponent("." + target.lastPathComponent + ".isharepart")
            try await pumpIntoFile(job, index, channel: channel, path: file.path, handle: part)
            if engine.macFS.fileExists(at: target) { try engine.macFS.removeItem(at: target) }
            try engine.macFS.moveItem(at: part, to: target)
        }
        job.transfer.items[index].phase = .done
        job.transfer.items[index].destination = rootDir.path
        job.transfer.items[index].progress.bytesDone = job.transfer.items[index].progress.bytesTotal ?? 0
        job.transfer.items[index].progress.bytesPerSecond = 0
    }

    private func pumpIntoFile(
        _ job: Job, _ index: Int, channel: any FileChannel, path: String,
        handle part: URL
    ) async throws {
        FileManager.default.createFile(atPath: part.path, contents: nil)
        let fileHandle = try FileHandle(forWritingTo: part)
        defer { try? fileHandle.close() }
        var sampler = SpeedSampler()
        let stream = await channel.read(path)
        for try await chunk in stream {
            try checkCancelled(job)
            fileHandle.write(chunk)
            var item = job.transfer.items[index]
            item.progress.bytesDone += Int64(chunk.count)
            sampler.record(item.progress.bytesDone)
            item.progress.bytesPerSecond = sampler.bytesPerSecond
            job.transfer.items[index] = item
            throttleEmit(job, index)
        }
    }

    private func pumpDeviceToMac(
        _ job: Job, _ index: Int, channel: any FileChannel, path: String,
        to finalURL: URL, expectedTotal: Int64
    ) async throws {
        let part = finalURL.deletingLastPathComponent()
            .appendingPathComponent("." + finalURL.lastPathComponent + ".isharepart")
        defer { if engine.macFS.fileExists(at: part) { try? engine.macFS.removeItem(at: part) } }
        job.transfer.items[index].progress.bytesTotal = expectedTotal
        try await pumpIntoFile(job, index, channel: channel, path: path, handle: part)
        if engine.macFS.fileExists(at: finalURL) { try engine.macFS.removeItem(at: finalURL) }
        try engine.macFS.moveItem(at: part, to: finalURL)
        job.transfer.items[index].phase = .done
        job.transfer.items[index].destination = finalURL.path
        job.transfer.items[index].progress.bytesPerSecond = 0
    }

    // MARK: Upload (Mac → device)

    func runUpload(_ job: Job, _ index: Int, root: Root, folder: String, srcURL: URL) async throws {
        let channel = try await channel(root)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: srcURL.path, isDirectory: &isDir) else {
            throw TransferFailure.local("source missing: \(srcURL.path)")
        }
        if isDir.boolValue {
            try await uploadDirectory(job, index, channel: channel, root: root, folder: folder, srcURL: srcURL)
        } else {
            let name = srcURL.lastPathComponent
            let size = try engine.macFS.fileSize(at: srcURL)
            let finalPath = try await resolveDeviceCollision(
                job, index, channel: channel, source: srcURL.path,
                folder: folder, candidateName: name, incomingSize: size)
            guard let finalPath else { return }
            try await uploadSingleFile(job, index, channel: channel, srcURL: srcURL, folder: folder, finalName: (finalPath as NSString).lastPathComponent, size: size)
        }
    }

    private func uploadDirectory(
        _ job: Job, _ index: Int, channel: any FileChannel, root: Root, folder: String, srcURL: URL
    ) async throws {
        let name = srcURL.lastPathComponent
        let targetFolder = try await resolveDeviceCollision(
            job, index, channel: channel, source: srcURL.path,
            folder: folder, candidateName: name, incomingSize: nil, isDirectory: true)
        guard let targetFolder else { return }
        try await channel.makeDirectory(joining(folder, targetFolder))
        let enumerator = FileManager.default.enumerator(at: srcURL, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey])
        var done: Int64 = 0
        while let item = enumerator?.nextObject() as? URL {
            try checkCancelled(job)
            let values = try item.resourceValues(forKeys: [.isDirectoryKey])
            let relative = item.path.replacingOccurrences(of: srcURL.path + "/", with: "")
            if values.isDirectory ?? false {
                try await channel.makeDirectory(joining(joining(folder, targetFolder), relative))
            } else {
                let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                try await uploadSingleFile(
                    job, index, channel: channel, srcURL: item,
                    folder: joining(folder, targetFolder) + "/" + (relative as NSString).deletingLastPathComponent,
                    finalName: item.lastPathComponent, size: size)
            }
        }
        job.transfer.items[index].phase = .done
        job.transfer.items[index].destination = joining(folder, targetFolder)
        job.transfer.items[index].progress.bytesPerSecond = 0
    }

    private func uploadSingleFile(
        _ job: Job, _ index: Int, channel: any FileChannel, srcURL: URL,
        folder: String, finalName: String, size: Int64
    ) async throws {
        let folderPath = folder == "/" || folder.isEmpty ? "" : folder
        let part = joining(folderPath, "." + finalName + ".isharepart")
        let final = joining(folderPath, finalName)
        defer { Task { try? await channel.remove(part) } }

        var sampler = SpeedSampler()
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                let fileHandle = try FileHandle(forReadingFrom: srcURL)
                defer { try? fileHandle.close() }
                while true {
                    if Task.isCancelled { throw CancellationError() }
                    let chunk = try fileHandle.read(upToCount: 512 * 1024) ?? Data()
                    if chunk.isEmpty { break }
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        try await channel.write(part, contents: stream)
        try checkCancelled(job)
        job.transfer.items[index].progress.bytesDone += size
        job.transfer.items[index].progress.bytesTotal = max(job.transfer.items[index].progress.bytesTotal ?? 0, job.transfer.items[index].progress.bytesDone)
        sampler.record(job.transfer.items[index].progress.bytesDone)
        job.transfer.items[index].progress.bytesPerSecond = sampler.bytesPerSecond
        throttleEmit(job, index)
        // Overwrite already cleared the target during collision resolution;
        // rename the temp into place atomically.
        try await channel.rename(part, to: final)
        job.transfer.items[index].destination = final
        job.transfer.items[index].phase = .done
    }

    // MARK: Device → device copy

    func runCopyDevice(
        _ job: Job, _ index: Int, srcRoot: Root, srcPath: String, dstRoot: Root, dstFolder: String
    ) async throws {
        let src = try await channel(srcRoot)
        let info = try await src.info(srcPath)
        let name = (srcPath as NSString).lastPathComponent
        if info.kind == .file {
            let dst = try await channel(dstRoot)
            let finalPath = try await resolveDeviceCollision(
                job, index, channel: dst, source: srcPath, folder: dstFolder,
                candidateName: name, incomingSize: info.size)
            guard let finalPath else { return }
            try await pumpDeviceToDevice(job, index, src: src, srcPath: srcPath, dst: dst, partPath: joining(dstFolder, "." + name + ".isharepart"), finalPath: finalPath, size: info.size ?? 0)
        } else {
            // Directory: replicate structure then copy files.
            let dst = try await channel(dstRoot)
            let targetFolder = try await resolveDeviceCollision(
                job, index, channel: dst, source: srcPath, folder: dstFolder,
                candidateName: name, incomingSize: nil, isDirectory: true)
            guard let targetFolder else { return }
            let plan = try await walkDevice(channel: src, path: srcPath)
            let base = joining(dstFolder, targetFolder)
            for dir in plan.dirs { try await dst.makeDirectory(joining(base, dir)) }
            for file in plan.files {
                try checkCancelled(job)
                let part = joining(base + "/" + (file.relative as NSString).deletingLastPathComponent,
                                   "." + (file.relative as NSString).lastPathComponent + ".isharepart")
                try await pumpDeviceToDevice(job, index, src: src, srcPath: file.path, dst: dst,
                                             partPath: part,
                                             finalPath: joining(base, file.relative), size: file.size)
            }
            job.transfer.items[index].phase = .done
            job.transfer.items[index].destination = base
        }
    }

    private func pumpDeviceToDevice(
        _ job: Job, _ index: Int, src: any FileChannel, srcPath: String,
        dst: any FileChannel, partPath: String, finalPath: String, size: Int64
    ) async throws {
        defer { Task { try? await dst.remove(partPath) } }
        let readStream = await src.read(srcPath)
        let progressStream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                var sent: Int64 = 0
                for try await chunk in readStream {
                    try checkCancelled(job)
                    sent += Int64(chunk.count)
                    var item = job.transfer.items[index]
                    item.progress.bytesDone = sent
                    item.progress.bytesTotal = size
                    job.transfer.items[index] = item
                    throttleEmit(job, index)
                    continuation.yield(chunk)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        try await dst.write(partPath, contents: progressStream)
        try checkCancelled(job)
        try await dst.rename(partPath, to: finalPath)
        job.transfer.items[index].destination = finalPath
        job.transfer.items[index].phase = .done
    }

    // MARK: Move

    func runMoveSameRoot(
        _ job: Job, _ index: Int, root: Root, fromPath: String, toFolder: String
    ) async throws {
        // Moving a folder into itself or a descendant loses data — reject first.
        if toFolder == fromPath || toFolder.hasPrefix(fromPath + "/") {
            throw TransferFailure.rejected("cannot move a folder into itself")
        }
        let channel = try await channel(root)
        let name = (fromPath as NSString).lastPathComponent
        let candidate = joining(toFolder, name)
        var finalName = name
        if (try? await channel.info(candidate)) != nil {
            let decision = await resolveCollision(job, index, source: fromPath, destination: candidate, incomingSize: nil)
            switch decision {
            case .overwrite: try await channel.remove(candidate)
            case .keep: finalName = try await uniqueDeviceName(channel: channel, folder: toFolder, name: name)
            case .skip: job.transfer.items[index].phase = .skipped; return
            case .stop: throw CancellationError()
            }
        }
        try await channel.rename(fromPath, to: joining(toFolder, finalName))
        job.transfer.items[index].destination = joining(toFolder, finalName)
        job.transfer.items[index].phase = .done
    }

    func runMoveCrossRoot(
        _ job: Job, _ index: Int, srcRoot: Root, srcPath: String, dstRoot: Root, dstFolder: String
    ) async throws {
        // Copy first (composite item); delete the source only after success.
        try await runCopyDevice(job, index, srcRoot: srcRoot, srcPath: srcPath, dstRoot: dstRoot, dstFolder: dstFolder)
        guard job.transfer.items[index].phase == .done else { return }
        let src = try await channel(srcRoot)
        try await removeRecursive(channel: src, path: srcPath)
    }

    // MARK: Delete (recursive)

    func runDelete(_ job: Job, _ index: Int, root: Root, path: String) async throws {
        let channel = try await channel(root)
        try await removeRecursive(channel: channel, path: path)
        job.transfer.items[index].phase = .done
    }

    private func removeRecursive(channel: any FileChannel, path: String) async throws {
        do {
            try await channel.remove(path)
            return   // file, or empty directory
        } catch DeviceFileError.directoryNotEmpty {
            for entry in try await channel.list(path) {
                try await removeRecursive(channel: channel, path: joining(path, entry.name))
            }
            try await channel.remove(path)   // now empty (retry once per level)
        } catch DeviceFileError.notFound {
            // already gone = success
        }
    }

    // MARK: Rename

    func runRename(_ job: Job, _ index: Int, root: Root, path: String, newName: String) async throws {
        guard !newName.isEmpty, !newName.contains("/"), !newName.contains(":") else {
            throw TransferFailure.rejected("invalid name: \(newName)")
        }
        let channel = try await channel(root)
        let folder = (path as NSString).deletingLastPathComponent
        let oldName = (path as NSString).lastPathComponent
        let candidate = joining(folder, newName)
        let caseOnly = newName.caseInsensitiveCompare(oldName) == .orderedSame
        if !caseOnly, (try? await channel.info(candidate)) != nil {
            let decision = await resolveCollision(job, index, source: path, destination: candidate, incomingSize: nil)
            switch decision {
            case .overwrite: try await channel.remove(candidate)
            case .keep:
                let unique = try await uniqueDeviceName(channel: channel, folder: folder, name: newName)
                try await channel.rename(path, to: joining(folder, unique))
                job.transfer.items[index].destination = joining(folder, unique)
                job.transfer.items[index].phase = .done
                return
            case .skip: job.transfer.items[index].phase = .skipped; return
            case .stop: throw CancellationError()
            }
        }
        try await channel.rename(path, to: candidate)
        job.transfer.items[index].destination = candidate
        job.transfer.items[index].phase = .done
    }

    // MARK: New folder (always auto-suffix, Finder-style)

    func runNewFolder(_ job: Job, _ index: Int, root: Root, folder: String, name: String) async throws {
        let channel = try await channel(root)
        let unique = try await uniqueDeviceFolderName(channel: channel, folder: folder, name: name)
        try await channel.makeDirectory(joining(folder, unique))
        job.transfer.items[index].destination = joining(folder, unique)
        job.transfer.items[index].phase = .done
    }
}

// MARK: - Shared helpers (queue actor scope)

enum CollisionOutcome { case overwrite, keep(String), skip, stop }

extension TransferQueue {
    func checkCancelled(_ job: Job) throws {
        if job.cancelRequested { throw CancellationError() }
        try Task.checkCancellation()
    }

    func joining(_ folder: String, _ name: String) -> String {
        if folder.isEmpty || folder == "/" { return "/" + name }
        return folder.hasSuffix("/") ? folder + name : folder + "/" + name
    }

    /// Collision on the Mac: returns the final URL, nil for skip/stop.
    func resolveMacCollision(
        _ job: Job, _ index: Int, source: String, candidate: URL, incomingSize: Int64?
    ) async throws -> URL? {
        guard engine.macFS.fileExists(at: candidate) else { return candidate }
        let decision = await resolveCollision(
            job, index, source: source, destination: candidate.path,
            incomingSize: incomingSize)
        switch decision {
        case .overwrite: return candidate
        case .keep:
            var url = candidate
            var n = 2
            while engine.macFS.fileExists(at: url) {
                url = candidate.deletingLastPathComponent()
                    .appendingPathComponent(suffixed(candidate.lastPathComponent, n))
                n += 1
            }
            return url
        case .skip:
            job.transfer.items[index].phase = .skipped
            return nil
        case .stop:
            throw CancellationError()
        }
    }

    /// Collision on the device: returns the final NAME, nil for skip/stop.
    func resolveDeviceCollision(
        _ job: Job, _ index: Int, channel: any FileChannel, source: String,
        folder: String, candidateName: String, incomingSize: Int64?,
        isDirectory: Bool = false
    ) async throws -> String? {
        let candidate = joining(folder, candidateName)
        guard (try? await channel.info(candidate)) != nil else { return candidateName }
        let decision = await resolveCollision(
            job, index, source: source, destination: candidate, incomingSize: incomingSize)
        switch decision {
        case .overwrite:
            try? await channel.remove(candidate)
            return candidateName
        case .keep:
            let names = try await channel.list(folder).map(\.name)
            var n = 2
            while names.contains(suffixed(candidateName, n)) { n += 1 }
            return suffixed(candidateName, n)
        case .skip:
            job.transfer.items[index].phase = .skipped
            return nil
        case .stop:
            throw CancellationError()
        }
    }

    /// Applies the job's policy to one collision. `.ask` consults the responder
    /// (nil responder degrades to keep-both).
    func resolveCollision(
        _ job: Job, _ index: Int, source: String, destination: String, incomingSize: Int64?
    ) async -> CollisionOutcome {
        switch job.policy {
        case .overwrite: return .overwrite
        case .keepBoth: return .keep(destination)
        case .skip: return .skip
        case .ask(let responder):
            let resolution = await responder.resolve(TransferConflict(
                source: source, destination: destination,
                existingKind: .file, existingSize: nil, incomingSize: incomingSize))
            switch resolution {
            case .overwrite: return .overwrite
            case .keepBoth: return .keep(destination)
            case .skip: return .skip
            case .stop:
                job.cancelRequested = true
                return .stop
            }
        }
    }

    func uniqueDeviceName(channel: any FileChannel, folder: String, name: String) async throws -> String {
        let names = try await channel.list(folder).map(\.name)
        var n = 2
        while names.contains(suffixed(name, n)) { n += 1 }
        return suffixed(name, n)
    }

    func uniqueDeviceFolderName(channel: any FileChannel, folder: String, name: String) async throws -> String {
        let names = try await channel.list(folder).map(\.name)
        guard names.contains(name) else { return name }
        var n = 2
        while names.contains("\(name) folder \(n)") { n += 1 }
        return "\(name) folder \(n)"
    }

    func suffixed(_ name: String, _ n: Int) -> String {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        return ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
    }

    // Device tree walk for directory copies.
    struct DeviceWalk {
        var dirs: [String] = []       // relative
        var files: [(relative: String, path: String, size: Int64)] = []
    }

    func walkDevice(channel: any FileChannel, path: String) async throws -> DeviceWalk {
        var walk = DeviceWalk()
        try await walkDevice(channel: channel, path: path, relative: "", into: &walk)
        return walk
    }

    private func walkDevice(
        channel: any FileChannel, path: String, relative: String,
        into walk: inout DeviceWalk
    ) async throws {
        for entry in try await channel.list(path) {
            let childRelative = relative.isEmpty ? entry.name : relative + "/" + entry.name
            if entry.kind == .directory {
                walk.dirs.append(childRelative)
                try await walkDevice(channel: channel, path: joining(path, entry.name),
                                     relative: childRelative, into: &walk)
            } else {
                walk.files.append((childRelative, joining(path, entry.name), entry.size ?? 0))
            }
        }
    }

    /// Progress events at most every ~100 ms or 1 MiB delta.
    func throttleEmit(_ job: Job, _ index: Int) {
        let key = job.transfer.items[index].id
        let now = Date()
        let bytes = job.transfer.items[index].progress.bytesDone
        if let last = lastEmits[key] {
            let dt = now.timeIntervalSince(last.date)
            let db = bytes - last.bytes
            guard dt > 0.1 || db > 1_048_576 else { return }
        }
        lastEmits[key] = (now, bytes)
        emit()
    }
}
