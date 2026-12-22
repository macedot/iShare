import XCTest
@testable import FileChannel

final class InMemoryChannelTests: XCTestCase {
    private func dataStream(_ data: Data, chunk: Int = 7) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunk, data.count)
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

    func testListRootAndNested() async throws {
        let channel = InMemoryChannel()
        await channel.seedDirectory("/DCIM")
        await channel.seedDirectory("/DCIM/100APPLE")
        await channel.seedFile("/DCIM/100APPLE/IMG_0001.HEIC", data: Data([1, 2, 3]))

        let root = try await channel.list("/")
        XCTAssertEqual(root.map(\.name), ["DCIM"])
        XCTAssertEqual(root.first?.kind, .directory)

        let dcim = try await channel.list("/DCIM")
        XCTAssertEqual(dcim.map(\.name), ["100APPLE"])

        let sub = try await channel.list("/DCIM/100APPLE")
        XCTAssertEqual(sub.count, 1)
        XCTAssertEqual(sub[0].path, "/DCIM/100APPLE/IMG_0001.HEIC")
        XCTAssertEqual(sub[0].kind, .file)
        XCTAssertEqual(sub[0].size, 3)
    }

    func testListOnFileThrowsNotADirectory() async throws {
        let channel = InMemoryChannel()
        await channel.seedFile("/hello.txt", data: Data("x".utf8))
        do {
            _ = try await channel.list("/hello.txt")
            XCTFail("expected notADirectory")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notADirectory)
        }
    }

    func testListMissingThrowsNotFound() async throws {
        let channel = InMemoryChannel()
        do {
            _ = try await channel.list("/nope")
            XCTFail("expected notFound")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testInfoFileAndDirectory() async throws {
        let channel = InMemoryChannel()
        let when = Date(timeIntervalSince1970: 100)
        await channel.seedFile("/a.txt", data: Data(repeating: 9, count: 42), modifiedAt: when)
        await channel.seedDirectory("/d")

        let file = try await channel.info("/a.txt")
        XCTAssertEqual(file.kind, .file)
        XCTAssertEqual(file.size, 42)
        XCTAssertEqual(file.modifiedAt, when)

        let dir = try await channel.info("/d")
        XCTAssertEqual(dir.kind, .directory)
        XCTAssertNil(dir.size)
    }

    func testMkdirAlreadyExistsAndCreatesIntermediates() async throws {
        let channel = InMemoryChannel()
        try await channel.makeDirectory("/a")
        do {
            try await channel.makeDirectory("/a")
            XCTFail("expected alreadyExists")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .alreadyExists)
        }
        // Device-verified: AFC MakeDir creates intermediate directories (mkdir -p).
        try await channel.makeDirectory("/missing/b/c")
        let c = try await channel.list("/missing/b")
        XCTAssertEqual(c.map(\.name), ["c"])
        let missing = try await channel.list("/missing")
        XCTAssertEqual(missing.map(\.name), ["b"])
    }

    func testRemoveSemantics() async throws {
        let channel = InMemoryChannel()
        await channel.seedDirectory("/d")
        await channel.seedFile("/d/f.txt", data: Data([1]))
        do {
            try await channel.remove("/d")
            XCTFail("expected directoryNotEmpty")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .directoryNotEmpty)
        }
        try await channel.remove("/d/f.txt")
        try await channel.remove("/d")
        do {
            try await channel.remove("/d")
            XCTFail("expected notFound")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testRenameFileAndDirectoryWithContents() async throws {
        let channel = InMemoryChannel()
        await channel.seedDirectory("/d/sub")
        await channel.seedFile("/d/sub/f.txt", data: Data("hello".utf8))

        try await channel.rename("/d/sub/f.txt", to: "/d/sub/g.txt")
        let listing = try await channel.list("/d/sub")
        XCTAssertEqual(listing.map(\.name), ["g.txt"])

        try await channel.rename("/d/sub", to: "/d/moved")
        let moved = try await channel.list("/d/moved")
        XCTAssertEqual(moved.map(\.name), ["g.txt"])
        let content = try await readAll(await channel.read("/d/moved/g.txt"))
        XCTAssertEqual(content, Data("hello".utf8))

        let oldSub = try await channel.list("/d")
        XCTAssertEqual(oldSub.map(\.name), ["moved"])
    }

    func testRenameToExistingThrowsAlreadyExists() async throws {
        let channel = InMemoryChannel()
        await channel.seedFile("/a.txt", data: Data([1]))
        await channel.seedFile("/b.txt", data: Data([2]))
        do {
            try await channel.rename("/a.txt", to: "/b.txt")
            XCTFail("expected alreadyExists")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .alreadyExists)
        }
        // Source must be intact after the failed rename.
        let content = try await readAll(await channel.read("/a.txt"))
        XCTAssertEqual(content, Data([1]))
    }

    func testRenameMissingThrowsNotFound() async throws {
        let channel = InMemoryChannel()
        do {
            try await channel.rename("/ghost", to: "/now-here")
            XCTFail("expected notFound")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testWriteAndChunkedReadRoundTrip() async throws {
        let channel = InMemoryChannel()
        let payload = Data((0..<10_000).map { UInt8($0 % 251) })
        try await channel.write("/big.bin", contents: dataStream(payload, chunk: 1000))
        let back = try await readAll(await channel.read("/big.bin", chunkSize: 512))
        XCTAssertEqual(back, payload)
    }

    func testWriteReplacesExistingContent() async throws {
        let channel = InMemoryChannel()
        await channel.seedFile("/f.bin", data: Data(repeating: 1, count: 100))
        try await channel.write("/f.bin", contents: dataStream(Data([7, 8, 9])))
        let info = try await channel.info("/f.bin")
        XCTAssertEqual(info.size, 3)
    }

    func testWriteErrorModes() async throws {
        let channel = InMemoryChannel()
        await channel.seedDirectory("/d")

        do {
            try await channel.write("/d", contents: dataStream(Data([1])))
            XCTFail("expected isDirectory")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .isDirectory)
        }
        do {
            try await channel.write("/missing/f.txt", contents: dataStream(Data([1])))
            XCTFail("expected notFound")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testWriteNoSpaceLeft() async throws {
        let channel = InMemoryChannel(freeBytes: 10)
        do {
            try await channel.write("/f.bin", contents: dataStream(Data(repeating: 1, count: 11)))
            XCTFail("expected noSpaceLeft")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .noSpaceLeft)
        }
        try await channel.write("/f.bin", contents: dataStream(Data(repeating: 1, count: 10)))
    }

    func testSourceStreamFailureSurfacesAndWritesNothing() async throws {
        let channel = InMemoryChannel()
        let broken = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(Data([1, 2]))
            continuation.finish(throwing: DeviceFileError.deviceDisconnected)
        }
        do {
            try await channel.write("/f.bin", contents: broken)
            XCTFail("expected deviceDisconnected")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .deviceDisconnected)
        }
        do {
            _ = try await channel.info("/f.bin")
            XCTFail("partial file must not exist")
        } catch let error as DeviceFileError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testDeviceInfo() async throws {
        let channel = InMemoryChannel(model: "Test iPhone", freeBytes: 1234)
        let info = try await channel.deviceInfo()
        XCTAssertEqual(info.model, "Test iPhone")
        XCTAssertEqual(info.freeBytes, 1234)
    }

    // MARK: Search (recursive, breadth-first, case-insensitive)

    private func collect(_ stream: AsyncThrowingStream<Entry, Error>, limit: Int = 100) async throws -> [Entry] {
        var out: [Entry] = []
        for try await entry in stream {
            out.append(entry)
            if out.count >= limit { break }
        }
        return out
    }

    func testSearchFindsNestedMatchesBreadthFirst() async throws {
        let channel = InMemoryChannel()
        await channel.seedDirectory("/a/b/c")
        await channel.seedFile("/a/b/file1.txt", data: Data([1]))
        await channel.seedFile("/a/Photo1.jpg", data: Data([1]))
        await channel.seedFile("/top.txt", data: Data([1]))
        await channel.seedFile("/a/b/c/deep.png", data: Data([1]))

        let results = try await collect(channel.search(from: "/", query: "1"))
        // BFS from /: /a (no match) → Photo1.jpg (match), then /a/b → file1.txt.
        XCTAssertEqual(results.map(\.path), ["/a/Photo1.jpg", "/a/b/file1.txt"])
    }

    func testSearchIsCaseInsensitive() async throws {
        let channel = InMemoryChannel()
        await channel.seedFile("/a/Photo1.jpg", data: Data([1]))
        let results = try await collect(channel.search(from: "/", query: "PHOTO"))
        XCTAssertEqual(results.map(\.path), ["/a/Photo1.jpg"])
    }

    func testSearchMatchesDirectories() async throws {
        let channel = InMemoryChannel()
        await channel.seedDirectory("/DCIM/100APPLE")
        let results = try await collect(channel.search(from: "/", query: "dcim"))
        XCTAssertEqual(results.map(\.path), ["/DCIM"])
        XCTAssertEqual(results.first?.kind, .directory)
    }

    func testSearchRespectsMaxResults() async throws {
        let channel = InMemoryChannel()
        await channel.seedFile("/x1", data: Data([1]))
        await channel.seedFile("/x2", data: Data([1]))
        await channel.seedFile("/x3", data: Data([1]))
        let results = try await collect(
            channel.search(from: "/", query: "x", options: SearchOptions(maxResults: 2)))
        XCTAssertEqual(results.count, 2)
    }

    func testSearchFromSubdirectoryOnlySearchesSubtree() async throws {
        let channel = InMemoryChannel()
        await channel.seedDirectory("/a")
        await channel.seedFile("/outside.txt", data: Data([1]))
        await channel.seedFile("/a/inside.txt", data: Data([1]))
        let results = try await collect(channel.search(from: "/a", query: "txt"))
        XCTAssertEqual(results.map(\.path), ["/a/inside.txt"])
    }

    func testSearchNoMatchesFinishesEmpty() async throws {
        let channel = InMemoryChannel()
        await channel.seedFile("/hello.txt", data: Data([1]))
        let results = try await collect(channel.search(from: "/", query: "zzz"))
        XCTAssertTrue(results.isEmpty)
    }
}
