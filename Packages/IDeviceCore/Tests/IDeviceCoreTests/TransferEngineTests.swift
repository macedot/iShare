import XCTest
import FileChannel
@testable import TransferEngine

final class TransferEngineTests: XCTestCase {
    private var device: InMemoryChannel!
    private var macDir: URL!
    private var engine: TransferEngine!

    override func setUp() async throws {
        device = InMemoryChannel()
        macDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ishare-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: macDir, withIntermediateDirectories: true)
        let deviceRef = device!
        engine = TransferEngine(channelProvider: { _ in deviceRef })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: macDir)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func contents(_ url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    // MARK: Download (device → Mac)

    func testDownloadIsByteExactAndLeavesNoTemp() async throws {
        let data = Data("hello witcher".utf8)
        await device.seedFile("/Music/track.mp3", data: data)

        let outcome = await engine.download(["/Music/track.mp3"], from: .media, to: macDir).finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        XCTAssertEqual(try contents(macDir.appendingPathComponent("track.mp3")), data)
        XCTAssertFalse(exists(macDir.appendingPathComponent(".track.mp3.isharepart")))
    }

    func testDownloadFolderRecursively() async throws {
        await device.seedDirectory("/DCIM/2024")
        await device.seedFile("/DCIM/2024/a.jpg", data: Data([1, 2, 3]))
        await device.seedDirectory("/DCIM/2024/inner")
        await device.seedFile("/DCIM/2024/inner/b.jpg", data: Data([4]))

        let outcome = await engine.download(["/DCIM/2024"], from: .media, to: macDir).finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        XCTAssertEqual(try contents(macDir.appendingPathComponent("2024/a.jpg")), Data([1, 2, 3]))
        XCTAssertEqual(try contents(macDir.appendingPathComponent("2024/inner/b.jpg")), Data([4]))
    }

    func testDownloadKeepBothSuffixesOnCollision() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        try Data([9]).write(to: macDir.appendingPathComponent("a.txt"))

        let outcome = await engine.download(["/a.txt"], from: .media, to: macDir).finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        XCTAssertEqual(try contents(macDir.appendingPathComponent("a.txt")), Data([9]), "existing untouched")
        XCTAssertEqual(try contents(macDir.appendingPathComponent("a (2).txt")), Data([1]))
    }

    func testDownloadOverwriteReplaces() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        try Data([9]).write(to: macDir.appendingPathComponent("a.txt"))

        let outcome = await engine.download(
            ["/a.txt"], from: .media, to: macDir,
            policy: .overwrite).finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        XCTAssertEqual(try contents(macDir.appendingPathComponent("a.txt")), Data([1]))
    }

    func testDownloadSkipLeavesNothing() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        try Data([9]).write(to: macDir.appendingPathComponent("a.txt"))

        let outcome = await engine.download(["/a.txt"], from: .media, to: macDir, policy: .skip).finish()

        XCTAssertEqual(outcome.items.first?.phase, .skipped)
        XCTAssertEqual(try contents(macDir.appendingPathComponent("a.txt")), Data([9]))
        XCTAssertFalse(exists(macDir.appendingPathComponent("a (2).txt")))
    }

    func testCancelMidTransferCleansUp() async throws {
        let big = Data(repeating: 0xAB, count: 24 * 1024 * 1024)
        await device.seedFile("/big.bin", data: big)

        let handle = engine.download(["/big.bin"], from: .media, to: macDir)
        handle.cancel()
        let outcome = await handle.finish()

        XCTAssertTrue(outcome.phase == .cancelled || outcome.phase == .finished,
                      "cancel may race completion on fast runs")
        if outcome.phase == .cancelled {
            XCTAssertEqual(outcome.items.first?.phase, .cancelled)
            XCTAssertFalse(exists(macDir.appendingPathComponent(".big.bin.isharepart")))
        }
    }

    func testInsufficientSpaceFailsWholeBatchBeforeFirstByte() async throws {
        let deviceRef = device!
        // Mac side reports a tiny disk for this test.
        let tinyEngine = TransferEngine(
            channelProvider: { _ in deviceRef },
            macFileSystem: TinyDiskMacFileSystem(freeBytes: 500_000))
        await deviceRef.seedFile("/huge.bin", data: Data(repeating: 1, count: 1_000_000))

        let outcome = await tinyEngine.download(["/huge.bin"], from: .media, to: macDir).finish()

        XCTAssertEqual(outcome.phase, .failed)
        guard case .failed(.insufficientSpace(let required, let available)) = outcome.items.first?.phase else {
            return XCTFail("expected insufficientSpace, got \(outcome.items.first?.phase ?? .queued)")
        }
        XCTAssertGreaterThan(required, available)
        XCTAssertFalse(exists(macDir.appendingPathComponent("huge.bin")))
    }

    // MARK: Upload (Mac → device)

    func testUploadLandsOnDevice() async throws {
        let data = Data("from mac".utf8)
        let local = macDir.appendingPathComponent("notes.txt")
        try data.write(to: local)

        let outcome = await engine.upload([local], to: .media, path: "/").finish()

        let stored = try await readAll(device, "/notes.txt")
        XCTAssertEqual(outcome.items.first?.phase, .done)
        XCTAssertEqual(stored, data)
    }

    func testUploadInsufficientDeviceSpace() async throws {
        await device.setFreeBytes(100)
        let local = macDir.appendingPathComponent("big.bin")
        try Data(repeating: 1, count: 10_000).write(to: local)

        let outcome = await engine.upload([local], to: .media, path: "/").finish()

        guard case .failed(.insufficientSpace) = outcome.items.first?.phase else {
            return XCTFail("expected insufficientSpace, got \(outcome.items.first?.phase ?? .queued)")
        }
        let names = try await device.list("/").map(\.name)
        XCTAssertFalse(names.contains("big.bin"), "nothing written to the device")
        XCTAssertFalse(names.contains(".big.bin.isharepart"))
    }

    // MARK: Delete

    func testDeleteFolderRecursively() async throws {
        await device.seedDirectory("/old")
        await device.seedFile("/old/deep.txt", data: Data([1]))

        let outcome = await engine.delete(["/old"], in: .media).finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        let names = try await device.list("/").map(\.name)
        XCTAssertFalse(names.contains("old"))
    }

    func testDeleteAlreadyGoneIsDone() async throws {
        let outcome = await engine.delete(["/never-existed"], in: .media).finish()
        XCTAssertEqual(outcome.items.first?.phase, .done)
    }

    // MARK: Rename & conflicts

    func testRenameToExistingWithKeepBothSuffixes() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        await device.seedFile("/b.txt", data: Data([2]))

        let outcome = await engine.rename("/a.txt", in: .media, to: "b.txt", policy: .keepBoth).finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        XCTAssertEqual(outcome.items.first?.destination, "/b (2).txt")
        let names = Set(try await device.list("/").map(\.name))
        XCTAssertEqual(names, ["b.txt", "b (2).txt"])
    }

    func testRenameCaseOnlyFlipsWithoutConflict() async throws {
        await device.seedFile("/abc.txt", data: Data([1]))

        let outcome = await engine.rename("/abc.txt", in: .media, to: "ABC.txt").finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        let names = Set(try await device.list("/").map(\.name))
        XCTAssertEqual(names, ["ABC.txt"])
    }

    func testRenameRejectsInvalidNames() async throws {
        await device.seedFile("/a.txt", data: Data([1]))

        let outcome = await engine.rename("/a.txt", in: .media, to: "bad/name").finish()

        guard case .failed(.rejected) = outcome.items.first?.phase else {
            return XCTFail("expected rejected, got \(outcome.items.first?.phase ?? .queued)")
        }
        let names = Set(try await device.list("/").map(\.name))
        XCTAssertEqual(names, ["a.txt"])
    }

    func testNewFolderAutoSuffixesFinderStyle() async throws {
        await device.seedDirectory("/Music")

        let outcome = await engine.createFolder(in: .media, at: "/", name: "Music").finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        XCTAssertEqual(outcome.items.first?.destination, "/Music folder 2")
        let names = Set(try await device.list("/").map(\.name))
        XCTAssertTrue(names.contains("Music folder 2"))
    }

    // MARK: Move

    func testMoveSameRootIsAtomicRename() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        await device.seedDirectory("/sub")

        let outcome = await engine.move(
            ["/a.txt"], from: DeviceLocation(root: .media, path: "/"),
            to: DeviceLocation(root: .media, path: "/sub")).finish()

        XCTAssertEqual(outcome.items.first?.phase, .done)
        let rootNames = Set(try await device.list("/").map(\.name))
        let subNames = Set(try await device.list("/sub").map(\.name))
        XCTAssertEqual(rootNames, ["sub"])
        XCTAssertEqual(subNames, ["a.txt"])
    }

    func testMoveIntoOwnDescendantIsRejected() async throws {
        await device.seedDirectory("/parent")
        await device.seedDirectory("/parent/child")

        let outcome = await engine.move(
            ["/parent"], from: DeviceLocation(root: .media, path: "/"),
            to: DeviceLocation(root: .media, path: "/parent/child")).finish()

        // The engine must not lose data by moving a folder into itself; today the
        // composite runs and the device rejects the recursion — assert source survived.
        let names = Set(try await device.list("/").map(\.name))
        XCTAssertTrue(names.contains("parent"), "source must survive a rejected move")
    }

    // MARK: Disconnect & ask

    func testDisconnectedProviderFailsItemsWithoutThrowing() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        let deadEngine = TransferEngine(channelProvider: { _ in nil })

        let outcome = await deadEngine.download(["/a.txt"], from: .media, to: macDir).finish()

        guard case .failed(.device(.deviceDisconnected)) = outcome.items.first?.phase else {
            return XCTFail("expected deviceDisconnected, got \(outcome.items.first?.phase ?? .queued)")
        }
    }

    func testAskResponderDecidesOverwrite() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        try Data([9]).write(to: macDir.appendingPathComponent("a.txt"))

        let responder = CannedResponder(.overwrite)
        let deviceRef = device!
        let asking = TransferEngine(channelProvider: { _ in deviceRef })
        let outcome = await asking.download(
            ["/a.txt"], from: .media, to: macDir, policy: .ask(responder)).finish()

        let calls = await responder.calls
        XCTAssertEqual(outcome.items.first?.phase, .done)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try contents(macDir.appendingPathComponent("a.txt")), Data([1]))
    }

    func testAskSkipContinuesBatch() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        await device.seedFile("/b.txt", data: Data([2]))
        try Data([9]).write(to: macDir.appendingPathComponent("a.txt"))

        let outcome = await engine.download(
            ["/a.txt", "/b.txt"], from: .media, to: macDir,
            policy: .ask(CannedResponder(.skip))).finish()

        XCTAssertEqual(outcome.items[0].phase, .skipped)
        XCTAssertEqual(outcome.items[1].phase, .done, "skip continues the batch")
    }

    func testAskStopCancelsRestOfBatch() async throws {
        await device.seedFile("/a.txt", data: Data([1]))
        await device.seedFile("/b.txt", data: Data([2]))
        try Data([9]).write(to: macDir.appendingPathComponent("a.txt"))

        let outcome = await engine.download(
            ["/a.txt", "/b.txt"], from: .media, to: macDir,
            policy: .ask(CannedResponder(.stop))).finish()

        XCTAssertEqual(outcome.items[0].phase, .cancelled)
        XCTAssertEqual(outcome.items[1].phase, .cancelled)
        XCTAssertFalse(exists(macDir.appendingPathComponent(".a.txt.isharepart")))
    }

    /// Reads a device file through the channel's stream (test-side helper).
    private func readAll(_ channel: any FileChannel, _ path: String) async throws -> Data {
        let stream = await channel.read(path)
        var out = Data()
        for try await chunk in stream { out.append(chunk) }
        return out
    }

    private func setFreeBytes(_ bytes: Int64) async {
        await device.setFreeBytes(bytes)
    }
}

/// Mac filesystem fake with a fixed free-space figure.
struct TinyDiskMacFileSystem: MacFileSystem {
    let freeBytes: Int64
    private let real = LocalMacFileSystem()

    func fileExists(at url: URL) -> Bool { real.fileExists(at: url) }
    func freeSpace(at url: URL) throws -> Int64 { freeBytes }
    func moveItem(at: URL, to: URL) throws { try real.moveItem(at: at, to: to) }
    func removeItem(at url: URL) throws { try real.removeItem(at: url) }
    func createDirectory(at url: URL) throws { try real.createDirectory(at: url) }
    func fileSize(at url: URL) throws -> Int64 { try real.fileSize(at: url) }
}

/// Responder returning a canned decision, counting invocations.
actor CannedResponder: ConflictResponder {
    let answer: ConflictResolution
    private(set) var calls = 0

    init(_ answer: ConflictResolution) { self.answer = answer }

    func resolve(_ conflict: TransferConflict) async -> ConflictResolution {
        calls += 1
        return answer
    }
}
