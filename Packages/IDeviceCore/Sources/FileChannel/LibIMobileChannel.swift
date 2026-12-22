import Foundation
import CStack
import Lockdown

/// Real `FileChannel` over the vendored libimobiledevice stack (ADR-2).
///
/// INVARIANT (`@unchecked Sendable` justification): every C handle (`device`,
/// `lockdownHandle`, `afc`, `houseArrest`) is created and touched exclusively on
/// `queue` — a serial DispatchQueue that also shields long transfers from
/// blocking unrelated operations.
public final class LibIMobileChannel: FileChannel, @unchecked Sendable {
    private let udid: String
    private let root: Root
    /// Where "/" of this channel maps inside the app container. VendDocuments
    /// fallbacks expose only the Documents subtree ("​/Documents").
    public private(set) var containerPath: String = "/"
    private let queue = DispatchQueue(label: "ishare.afc." + UUID().uuidString)

    // All guarded by `queue` confinement.
    private var device: IDevice?
    private var lockdownHandle: OpaquePointer?
    private var afc: OpaquePointer?
    private var houseArrest: OpaquePointer?

    private init(udid: String, root: Root) {
        self.udid = udid
        self.root = root
    }

    /// Opens lockdown, starts AFC (or house_arrest for app roots), and opens the
    /// channel. Throws typed errors only.
    public static func connect(
        udid: String, root: Root = .media, label: String = "iShare"
    ) async throws -> LibIMobileChannel {
        let channel = LibIMobileChannel(udid: udid, root: root)
        try await channel.run { try channel.openLocked(label: label) }
        return channel
    }

    deinit {
        // Best-effort teardown if the channel dies without close(); the queue
        // still exists and the handles were confined to it.
        queue.sync { self.teardownLocked() }
    }

    /// Explicit close (preferred over relying on deinit).
    public func close() async {
        try? await run { self.teardownLocked() }
    }

    // MARK: - Connection lifecycle (queue-confined)

    private func openLocked(label: String) throws {
        teardownLocked()
        let dev = try IDevice(udid: udid)
        device = dev

        var lockdown: OpaquePointer? = nil
        let lockdownError = lockdownd_client_new_with_handshake(dev.raw, &lockdown, label)
        guard lockdownError == LOCKDOWN_E_SUCCESS, let lockdown else {
            teardownLocked()
            throw LockdownError.map(lockdownError)
        }
        lockdownHandle = lockdown

        switch root {
        case .media:
            let service = try startServiceLocked("com.apple.afc")
            // (the lockdown descriptor has no free API in the pinned version)
            var client: OpaquePointer? = nil
            let error = afc_client_new(dev.raw, service, &client)
            guard error == AFC_E_SUCCESS, let client else { throw AFCErrors.map(error, "afc_client_new") }
            afc = client

        case .app(let bundleID):
            // Prefer the full container (VendContainer). Some apps only accept
            // the Documents grant — e.g. LANDrive fails VendContainer with
            // InstallationLookupFailed while VendDocuments works and exposes
            // exactly the Documents subtree (device-verified). Fall back
            // instead of failing.
            var houseArrestClient: OpaquePointer? = nil
            do {
                houseArrestClient = try openHouseArrestLocked(
                    dev: dev, lockdown: lockdown,
                    command: "VendContainer", bundleID: bundleID)
                containerPath = "/"
            } catch {
                houseArrestClient = try openHouseArrestLocked(
                    dev: dev, lockdown: lockdown,
                    command: "VendDocuments", bundleID: bundleID)
                containerPath = "/Documents"
            }
            houseArrest = houseArrestClient

            var client: OpaquePointer? = nil
            let error = afc_client_new_from_house_arrest_client(houseArrestClient, &client)
            guard error == AFC_E_SUCCESS, let client else {
                throw AFCErrors.map(error, "afc_client_new_from_house_arrest_client")
            }
            afc = client
        }
    }

    /// Opens a fresh house_arrest client, sends `command` (VendContainer or
    /// VendDocuments) for `bundleID`, and returns the client only when the
    /// device reports Complete. Frees the client on any failure so a fresh
    /// attempt (the other grant) starts clean.
    private func openHouseArrestLocked(
        dev: IDevice, lockdown: OpaquePointer, command: String, bundleID: String
    ) throws -> OpaquePointer {
        var service: UnsafeMutablePointer<lockdownd_service_descriptor>? = nil
        let serviceError = lockdownd_start_service(lockdown, "com.apple.mobile.house_arrest", &service)
        guard serviceError == LOCKDOWN_E_SUCCESS, let service else {
            throw LockdownError.map(serviceError,
                                    serviceIdentifier: "com.apple.mobile.house_arrest")
        }
        var client: OpaquePointer? = nil
        let newError = house_arrest_client_new(dev.raw, service, &client)
        guard newError == HOUSE_ARREST_E_SUCCESS, let client else {
            throw DeviceFileError.appContainerRejected(
                "house_arrest_client_new failed (\(newError.rawValue))")
        }
        let requestError = house_arrest_send_command(client, command, bundleID)
        guard requestError == HOUSE_ARREST_E_SUCCESS else {
            house_arrest_client_free(client)
            throw DeviceFileError.appContainerRejected(
                "request failed (\(requestError.rawValue))")
        }
        var result: plist_t? = nil
        let resultError = house_arrest_get_result(client, &result)
        guard resultError == HOUSE_ARREST_E_SUCCESS, let result else {
            house_arrest_client_free(client)
            throw DeviceFileError.appContainerRejected("no result (\(resultError.rawValue))")
        }
        defer { plist_free(result) }
        let status = plistString(plist_dict_get_item(result, "Status"))
        guard status == "Complete" else {
            house_arrest_client_free(client)
            throw DeviceFileError.appContainerRejected(
                plistString(plist_dict_get_item(result, "Error")) ?? "rejected")
        }
        return client
    }

    private func startServiceLocked(_ identifier: String) throws -> UnsafeMutablePointer<lockdownd_service_descriptor> {
        guard let lockdown = lockdownHandle else { throw DeviceFileError.deviceDisconnected }
        var service: UnsafeMutablePointer<lockdownd_service_descriptor>? = nil
        let error = lockdownd_start_service(lockdown, identifier, &service)
        guard error == LOCKDOWN_E_SUCCESS, let service else {
            throw LockdownError.map(error, serviceIdentifier: identifier)
        }
        return service
    }

    private func teardownLocked() {
        if let afc { afc_client_free(afc); self.afc = nil }
        // house_arrest client owns the shared socket; free it AFTER the afc wrapper.
        if let houseArrest { house_arrest_client_free(houseArrest); self.houseArrest = nil }
        if let lockdown = lockdownHandle { lockdownd_client_free(lockdown); lockdownHandle = nil }
        device = nil // IDevice deinit calls idevice_free
    }

    private func reopenLocked(label: String) throws {
        try openLocked(label: label)
    }

    // MARK: - Queue plumbing

    private func run<T>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Runs `operation` on the queue; on a disconnected-channel error reopens the
    /// connection once and retries (ADR: reopen-on-error).
    private func perform<T>(_ operation: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
        try await run { [self] in
            guard let afc else { throw DeviceFileError.deviceDisconnected }
            do {
                return try operation(afc)
            } catch let error as DeviceFileError where error == .deviceDisconnected {
                try reopenLocked(label: "iShare")
                guard let reopened = self.afc else { throw DeviceFileError.deviceDisconnected }
                return try operation(reopened)
            }
        }
    }

    // MARK: - FileChannel

    public func list(_ path: String) async throws -> [Entry] {
        // VendDocuments fallback sessions deny listing the container root but
        // allow the Documents subtree. Expose "Documents" as the single root
        // folder so users can navigate into it like any other folder.
        if root != .media, containerPath != "/", path == "/" {
            return [Entry(path: "/Documents", name: "Documents", kind: .directory)]
        }
        return try await perform { afc in
            var names: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
            let error = afc_read_directory(afc, path, &names)
            guard error == AFC_E_SUCCESS else { throw AFCErrors.map(error, "list \(path)") }
            defer { if let names { afc_dictionary_free(names) } }

            let prefix = path == "/" ? "/" : path + "/"
            var entries: [Entry] = []
            var index = 0
            while let namePtr = names?[index] {
                let name = String(cString: namePtr)
                index += 1
                if name == "." || name == ".." { continue }
                let full = prefix + name
                var kind = EntryKind.file
                var size: Int64?
                var modifiedAt: Date?
                if let stat = self.statLocked(afc, full) {
                    kind = stat.kind
                    size = stat.size
                    modifiedAt = stat.modifiedAt
                }
                entries.append(Entry(path: full, name: name, kind: kind, size: size,
                                     modifiedAt: modifiedAt))
            }
            return entries.sorted { $0.name < $1.name }
        }
    }

    public func info(_ path: String) async throws -> EntryInfo {
        try await perform { afc in
            guard let stat = self.statLocked(afc, path) else { throw DeviceFileError.notFound }
            return EntryInfo(path: path, kind: stat.kind, size: stat.size,
                             modifiedAt: stat.modifiedAt, createdAt: stat.createdAt)
        }
    }

    public func makeDirectory(_ path: String) async throws {
        try await perform { afc in
            let error = afc_make_directory(afc, path)
            guard error == AFC_E_SUCCESS else { throw AFCErrors.map(error, "mkdir \(path)") }
        }
    }

    public func remove(_ path: String) async throws {
        try await perform { afc in
            let error = afc_remove_path(afc, path)
            guard error == AFC_E_SUCCESS else { throw AFCErrors.map(error, "remove \(path)") }
        }
    }

    public func rename(_ from: String, to: String) async throws {
        try await perform { afc in
            let error = afc_rename_path(afc, from, to)
            guard error == AFC_E_SUCCESS else { throw AFCErrors.map(error, "rename \(from) → \(to)") }
        }
    }

    public func deviceInfo() async throws -> DeviceInfo {
        try await perform { afc in
            var pairs: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
            let error = afc_get_device_info(afc, &pairs)
            guard error == AFC_E_SUCCESS else { throw AFCErrors.map(error, "deviceInfo") }
            defer { if let pairs { afc_dictionary_free(pairs) } }

            var info = DeviceInfo()
            var values: [String: String] = [:]
            var index = 0
            while let keyPtr = pairs?[index] {
                let key = String(cString: keyPtr)
                if let valuePtr = pairs?[index + 1] {
                    values[key] = String(cString: valuePtr)
                }
                index += 2
            }
            info.model = values["Model"]
            info.totalBytes = Int64(values["FSTotalBytes"] ?? "")
            info.freeBytes = Int64(values["FSFreeBytes"] ?? "")
            info.blockSize = Int64(values["FSBlockSize"] ?? "")
            return info
        }
    }

    public func read(_ path: String, chunkSize: Int) async -> AsyncThrowingStream<Data, Error> {
        let bufferSize = max(64 * 1024, chunkSize)
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let cancelled = AtomicFlag()
        queue.async { [self] in
            guard let afc else {
                continuation.finish(throwing: DeviceFileError.deviceDisconnected)
                return
            }
            var handle: UInt64 = 0
            let openError = afc_file_open(afc, path, AFC_FOPEN_RDONLY, &handle)
            guard openError == AFC_E_SUCCESS else {
                continuation.finish(throwing: AFCErrors.map(openError, "open \(path)"))
                return
            }
            // closeHandle is safe to call from any thread; the flag makes it idempotent.
            let openHandle = handle
            let closeHandle: @Sendable () -> Void = { [weak self] in
                guard let self, !cancelled.flag, let afc = self.afc else { return }
                afc_file_close(afc, openHandle)
                cancelled.flag = true
            }
            continuation.onTermination = { [weak self] _ in
                self?.queue.async { closeHandle() }
            }

            let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 64)
            defer {
                buffer.deallocate()
                closeHandle()
            }
            while !cancelled.flag {
                var bytesRead: UInt32 = 0
                let error = afc_file_read(
                    afc, handle, buffer.assumingMemoryBound(to: CChar.self),
                    UInt32(bufferSize), &bytesRead)
                guard error == AFC_E_SUCCESS else {
                    continuation.finish(throwing: AFCErrors.map(error, "read \(path)"))
                    return
                }
                if bytesRead == 0 { break }
                let chunk = Data(bytes: buffer, count: Int(bytesRead))
                let _ = continuation.yield(with: .success(chunk))
            }
            continuation.finish()
        }
        return stream
    }

    public func write(_ path: String, contents: AsyncThrowingStream<Data, Error>) async throws {
        let handle: UInt64 = try await run { [self] in
            guard let afc else { throw DeviceFileError.deviceDisconnected }
            var h: UInt64 = 0
            // AFC_FOPEN_WRONLY: truncate-and-create, matching the protocol's write semantics.
            let error = afc_file_open(afc, path, AFC_FOPEN_WRONLY, &h)
            guard error == AFC_E_SUCCESS else { throw AFCErrors.map(error, "open w \(path)") }
            return h
        }
        do {
            for try await chunk in contents {
                try await run { [self] in
                    guard let afc else { throw DeviceFileError.deviceDisconnected }
                    var written: UInt32 = 0
                    let error = chunk.withUnsafeBytes { raw -> afc_error_t in
                        guard let base = raw.baseAddress else { return AFC_E_SUCCESS }
                        return afc_file_write(
                            afc, handle, base.assumingMemoryBound(to: CChar.self),
                            UInt32(raw.count), &written)
                    }
                    guard error == AFC_E_SUCCESS, Int(written) == chunk.count else {
                        throw AFCErrors.map(error, "write \(path)")
                    }
                }
            }
            try await run { [self] in
                if let afc { afc_file_close(afc, handle) }
            }
        } catch {
            // Best-effort close; the partial file stays (engine's temp-file strategy
            // handles cleanup at a higher level).
            try? await run { [self] in
                if let afc { afc_file_close(afc, handle) }
            }
            throw error
        }
    }

    // MARK: - AFC stat helper (queue-confined)

    private struct AFCStat {
        var kind: EntryKind
        var size: Int64?
        var modifiedAt: Date?
        var createdAt: Date?
    }

    private func statLocked(_ afc: OpaquePointer, _ path: String) -> AFCStat? {
        var pairs: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
        let error = afc_get_file_info(afc, path, &pairs)
        guard error == AFC_E_SUCCESS else { return nil }
        defer { if let pairs { afc_dictionary_free(pairs) } }

        var values: [String: String] = [:]
        var index = 0
        while let keyPtr = pairs?[index] {
            let key = String(cString: keyPtr)
            if let valuePtr = pairs?[index + 1] {
                values[key] = String(cString: valuePtr)
            }
            index += 2
        }
        let ifmt = values["st_ifmt"] ?? "S_IFREG"
        let kind: EntryKind = ifmt == "S_IFDIR" ? .directory : .file
        return AFCStat(
            kind: kind,
            size: kind == .file ? Int64(values["st_size"] ?? "") : nil,
            modifiedAt: Self.nanosToDate(values["st_mtime"]),
            createdAt: Self.nanosToDate(values["st_birthtime"]))
    }

    /// AFC reports times as integer nanoseconds since epoch (string-encoded).
    private static func nanosToDate(_ value: String?) -> Date? {
        guard let value, let nanos = Int64(value) else { return nil }
        return Date(timeIntervalSince1970: Double(nanos) / 1_000_000_000)
    }

    private func plistString(_ node: plist_t?) -> String? {
        guard let node else { return nil }
        var value: UnsafeMutablePointer<CChar>? = nil
        plist_get_string_val(node, &value)
        defer { free(value) }
        return value.map { String(cString: $0) }
    }
}

/// Thread-safe boolean for stream termination callbacks and queue-confined loops.
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var flag: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// `afc_error_t` → `DeviceFileError` mapping (ADR-5). Codes transcribed from the
/// pinned `afc.h` (see PLAN §3/§8); unknown codes degrade to `.io`, never crash.
enum AFCErrors {
    static func map(_ error: afc_error_t, _ context: String) -> DeviceFileError {
        switch error {
        case AFC_E_SUCCESS: return .io("success reported as error (\(context))")
        case AFC_E_OBJECT_NOT_FOUND: return .notFound
        case AFC_E_OBJECT_IS_DIR: return .isDirectory
        case AFC_E_PERM_DENIED: return .permissionDenied
        case AFC_E_OBJECT_EXISTS: return .alreadyExists
        case AFC_E_NO_SPACE_LEFT: return .noSpaceLeft
        case AFC_E_DIR_NOT_EMPTY: return .directoryNotEmpty
        case AFC_E_INVALID_ARG: return .invalidArgument
        case AFC_E_OBJECT_BUSY: return .busy
        case AFC_E_SERVICE_NOT_CONNECTED, AFC_E_MUX_ERROR: return .deviceDisconnected
        default: return .io("afc error \(error.rawValue) (\(context))")
        }
    }
}
