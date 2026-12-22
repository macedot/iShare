import XCTest
import Usbmux
import Lockdown
@testable import FileChannel

/// Real-device tests. Gated behind `ISHARE_INTEGRATION=1`; skipped otherwise
/// (see scripts/run-integration.sh). All writes happen in a scratch directory
/// `/ishare_it_<uuid>` and are removed afterwards — user data is never touched.
final class DeviceIntegrationTests: XCTestCase {
    private static let enabled = ProcessInfo.processInfo.environment["ISHARE_INTEGRATION"] == "1"

    private func requireDevice() throws -> String {
        guard Self.enabled else { throw XCTSkip("set ISHARE_INTEGRATION=1 to run device tests") }
        guard let udid = Usbmux.deviceList().first?.udid else {
            throw XCTSkip("no device visible via usbmuxd")
        }
        return udid
    }

    private func makeChannel(_ udid: String) async throws -> LibIMobileChannel {
        try await LibIMobileChannel.connect(udid: udid)
    }

    func testDeviceInfo() async throws {
        let channel = try await makeChannel(try requireDevice())
        let info = try await channel.deviceInfo()
        XCTAssertFalse(info.model?.isEmpty ?? true)
        XCTAssertNotNil(info.totalBytes)
        XCTAssertNotNil(info.freeBytes)
        XCTAssertEqual(info.blockSize, 4096)
    }

    func testListRootMatchesMediaLayout() async throws {
        let channel = try await makeChannel(try requireDevice())
        let entries = try await channel.list("/")
        let names = Set(entries.map(\.name))
        XCTAssertTrue(names.contains("DCIM"), "root entries: \(names)")
        XCTAssertTrue(entries.allSatisfy { !$0.name.hasPrefix(".") }, "dotfiles must be filtered")
    }

    func testListMissingThrowsNotFound() async throws {
        let channel = try await makeChannel(try requireDevice())
        do {
            _ = try await channel.list("/ishare_definitely_not_here")
            XCTFail("expected notFound")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testInfoOnDirectory() async throws {
        let channel = try await makeChannel(try requireDevice())
        let info = try await channel.info("/DCIM")
        XCTAssertEqual(info.kind, .directory)
    }

    func testMkdirCreatesIntermediateDirectories() async throws {
        // Device-verified: AFC MakeDir is mkdir -p.
        let channel = try await makeChannel(try requireDevice())
        let scratch = "/ishare_it_mkdir_\(UUID().uuidString.prefix(8))"
        defer { Task { try? await channel.remove(String(scratch)) } }
        try await channel.makeDirectory("\(scratch)/deep/nested")
        let nested = try await channel.list("\(scratch)/deep")
        XCTAssertEqual(nested.map(\.name), ["nested"])
        // remove() is single-level by design; deepest-first teardown here
        // (recursive deletion is the TransferEngine's job, Phase 3).
        try await channel.remove("\(scratch)/deep/nested")
        try await channel.remove("\(scratch)/deep")
        try await channel.remove(String(scratch))
    }

    func testFullRoundTripInScratchDirectory() async throws {
        let channel = try await makeChannel(try requireDevice())
        let scratch = "/ishare_it_\(UUID().uuidString.prefix(8))"

        defer {
            Task { try? await channel.remove("\(scratch)/inner/hello2.txt") }
            Task { try? await channel.remove("\(scratch)/hello.txt") }
            Task { try? await channel.remove("\(scratch)/inner") }
            Task { try? await channel.remove(String(scratch)) }
        }

        try await channel.makeDirectory(scratch)
        try await channel.makeDirectory("\(scratch)/inner")
        try await channel.makeDirectory("\(scratch)/inner/deep")

        let payload = Data("integration round trip \(Date())".utf8)
        try await channel.write("\(scratch)/hello.txt", contents: chunked(payload, size: 5))
        try await channel.rename("\(scratch)/hello.txt", to: "\(scratch)/inner/hello2.txt")

        let back = try await readAll(await channel.read("\(scratch)/inner/hello2.txt", chunkSize: 4))
        XCTAssertEqual(back, payload)

        let inner = try await channel.list("\(scratch)/inner")
        XCTAssertEqual(inner.map(\.name).sorted(), ["deep", "hello2.txt"])

        let info = try await channel.info("\(scratch)/inner/hello2.txt")
        XCTAssertEqual(info.size, Int64(payload.count))

        // Rename onto a missing target's parent must fail without side effects.
        do {
            try await channel.rename("\(scratch)/inner/hello2.txt", to: "\(scratch)/no/such/dir")
            XCTFail("expected notFound")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }

        try await channel.remove("\(scratch)/inner/deep")
        try await channel.remove("\(scratch)/inner/hello2.txt")
        try await channel.remove("\(scratch)/inner")
        // NOTE: scratch/hello.txt no longer exists — it was renamed to
        // inner/hello2.txt above; removing it again throws notFound (verified).
        try await channel.remove(scratch)

        do {
            _ = try await channel.list(scratch)
            XCTFail("scratch must be gone")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testUnplugRecoveryIsTypedNotCrash() async throws {
        // No unplugging here — just asserts typed errors are what surfaces for
        // ordinary device-side failures (missing paths) rather than raw C codes.
        let channel = try await makeChannel(try requireDevice())
        do {
            _ = try await channel.info("/ishare_it_nothing")
            XCTFail("expected notFound")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testVendContainerRejectsUnknownBundle() async throws {
        let udid = try requireDevice()
        do {
            _ = try await LibIMobileChannel.connect(udid: udid, root: .app(bundleID: "ishare.integration.not.installed"))
            XCTFail("expected appContainerRejected")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .appContainerRejected("ApplicationLookupFailed"))
        }
    }

    func testSearchFindsDCIMFromRoot() async throws {
        let channel = try await makeChannel(try requireDevice())
        var results: [Entry] = []
        for try await entry in channel.search(from: "/", query: "dcim", options: SearchOptions(maxResults: 50)) {
            results.append(entry)
            if results.count >= 50 { break }
        }
        XCTAssertTrue(results.contains { $0.path == "/DCIM" && $0.kind == .directory },
                      "expected /DCIM among \(results.map(\.path))")
    }

    func testSearchNoMatchesFinishesEmpty() async throws {
        let channel = try await makeChannel(try requireDevice())
        var results: [Entry] = []
        for try await entry in channel.search(from: "/DCIM", query: "ishare_definitely_absent_xyz") {
            results.append(entry)
        }
        XCTAssertTrue(results.isEmpty)
    }

    func testUserAppsReturnsInstalledApps() async throws {
        let udid = try requireDevice()
        let apps = try await AppCenter.userApps(device: IDevice(udid: udid))
        XCTAssertFalse(apps.isEmpty, "device reports no user apps")
        XCTAssertTrue(apps.allSatisfy { !$0.bundleID.isEmpty && !$0.name.isEmpty })
    }

    func testParallelAppContainerConnects() async throws {
        // Diagnostic for the UI's multi-fire app open: does the device tolerate
        // parallel house_arrest sessions for the same app? (DeviceStore
        // coalesces, so the app never does this — this pins device behavior.)
        let udid = try requireDevice()
        let apps = try await AppCenter.userApps(device: IDevice(udid: udid))
        guard let target = apps.first(where: { $0.bundleID == "fr.webrox.landrive" }) else {
            throw XCTSkip("LAN drive not installed")
        }
        async let a: LibIMobileChannel? = LibIMobileChannel.connect(
            udid: udid, root: .app(bundleID: target.bundleID))
        async let b: LibIMobileChannel? = LibIMobileChannel.connect(
            udid: udid, root: .app(bundleID: target.bundleID))
        async let c: LibIMobileChannel? = LibIMobileChannel.connect(
            udid: udid, root: .app(bundleID: target.bundleID))
        let (ca, cb, cc) = try await (a, b, c)
        for channel in [ca, cb, cc].compactMap({ $0 }) {
            let entries = try await channel.list(channel.containerPath)
            XCTAssertTrue(entries.contains { $0.name == "LANdrive" })
            try? await channel.close()
        }
    }

    func testLANDriveContainerOpensViaDocumentsFallback() async throws {
        // Device-specific regression: LANDrive declares File Sharing but its
        // VendContainer lookup fails — the VendDocuments fallback must open its
        // Documents subtree instead of surfacing the rejection.
        let udid = try requireDevice()
        let apps = try await AppCenter.userApps(device: IDevice(udid: udid))
        guard let landrive = apps.first(where: { $0.bundleID == "fr.webrox.landrive" }) else {
            throw XCTSkip("LAN drive not installed")
        }
        XCTAssertTrue(landrive.fileSharing == true)
        let channel = try await LibIMobileChannel.connect(
            udid: udid, root: .app(bundleID: landrive.bundleID))
        XCTAssertEqual(channel.containerPath, "/Documents")

        // The container root lists a single visible "Documents" folder (the
        // VendDocuments session denies listing the container root itself).
        let root = try await channel.list("/")
        XCTAssertEqual(root.map(\.name), ["Documents"])

        // And navigating into it reveals the LANdrive folder.
        let documents = try await channel.list("/Documents")
        XCTAssertTrue(documents.contains { $0.name == "LANdrive" },
                      "expected the LANdrive folder, got \(documents.map(\.name))")
    }

    private func chunked(_ data: Data, size: Int) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            var offset = 0
            while offset < data.count {
                let end = min(offset + size, data.count)
                continuation.yield(Data(data[offset..<end]))
                offset = end
            }
            continuation.finish()
        }
    }

    private func readAll(_ stream: AsyncThrowingStream<Data, Error>) async throws -> Data {
        var out = Data()
        for try await chunk in stream { out.append(chunk) }
        return out
    }
}
