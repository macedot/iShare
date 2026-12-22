import XCTest
@testable import DeviceMonitor

final class DeviceMonitorTests: XCTestCase {
    func testDeduperSuppressesDuplicateConnectsAndUnknownDisconnects() {
        var deduper = DeviceEventDeduper()
        XCTAssertEqual(deduper.process(.connected(udid: "a")), .connected(udid: "a"))
        XCTAssertNil(deduper.process(.connected(udid: "a")))
        XCTAssertEqual(deduper.process(.disconnected(udid: "a")), .disconnected(udid: "a"))
        XCTAssertNil(deduper.process(.disconnected(udid: "a")))
        XCTAssertNil(deduper.process(.disconnected(udid: "never-seen")))
    }

    func testDeduperReconnectAfterDisconnectIsEmitted() {
        var deduper = DeviceEventDeduper()
        _ = deduper.process(.connected(udid: "a"))
        _ = deduper.process(.disconnected(udid: "a"))
        XCTAssertEqual(deduper.process(.connected(udid: "a")), .connected(udid: "a"))
    }

    func testDeduperSeedSuppressesSnapshotDuplicates() {
        var deduper = DeviceEventDeduper(initiallyPresent: ["a", "b"])
        XCTAssertNil(deduper.process(.connected(udid: "a")))
        XCTAssertEqual(deduper.process(.disconnected(udid: "b")), .disconnected(udid: "b"))
        XCTAssertEqual(deduper.currentlyPresent, ["a"])
    }

    func testInMemoryMonitorBroadcastsAndFinishesOnNewStream() async {
        let monitor = InMemoryMonitor()
        let first = monitor.events()
        let collector = Task { () -> [DeviceEvent] in
            var events: [DeviceEvent] = []
            for await event in first { events.append(event) }
            return events
        }
        monitor.emit(.connected(udid: "x"))
        try? await Task.sleep(for: .milliseconds(50))

        // Starting a second stream must finish the first.
        let second = monitor.events()
        monitor.emit(.connected(udid: "y"))
        try? await Task.sleep(for: .milliseconds(50))
        let received = await collector.value
        XCTAssertEqual(received, [.connected(udid: "x")])

        // Take exactly one event; the second stream stays open (nothing finishes it).
        var secondEvents: [DeviceEvent] = []
        for await event in second {
            secondEvents.append(event)
            break
        }
        XCTAssertEqual(secondEvents, [.connected(udid: "y")])
    }
}
