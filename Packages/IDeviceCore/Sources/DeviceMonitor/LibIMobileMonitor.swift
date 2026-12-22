import Foundation
import Usbmux

/// Real `DeviceMonitor` backed by usbmuxd. Subscribes lazily on first `events()`
/// call; seeds the stream with the devices already present.
public final class LibIMobileMonitor: DeviceMonitor, @unchecked Sendable {
    private let feed = UsbmuxEventFeed()
    private let lock = NSLock()
    // Keyed by stream id: an old stream's onTermination must not clobber the
    // current stream's registration.
    private var continuations: [UUID: AsyncStream<DeviceEvent>.Continuation] = [:]
    private var deduper = DeviceEventDeduper()

    public init() {}

    public func events() -> AsyncStream<DeviceEvent> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            let superseded = Array(continuations.values)
            continuations.removeAll()
            deduper = DeviceEventDeduper()
            continuations[id] = continuation
            lock.unlock()
            // Finish outside the lock: finish() triggers onTermination synchronously,
            // which re-enters this lock.
            superseded.forEach { $0.finish() }

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                lock.lock()
                continuations[id] = nil
                lock.unlock()
                feed.setHandler(nil)
            }

            feed.setHandler { [weak self] event in
                self?.handle(event)
            }

            // Seed with already-present devices before the subscription replays them;
            // the deduper collapses any duplicates either way.
            for device in Usbmux.deviceList() {
                handle(UsbmuxEvent(kind: .deviceAdd, device: device))
            }
            feed.start()
        }
    }

    private func handle(_ event: UsbmuxEvent) {
        let mapped: DeviceEvent?
        switch event.kind {
        case .deviceAdd, .devicePaired: mapped = .connected(udid: event.device.udid)
        case .deviceRemove: mapped = .disconnected(udid: event.device.udid)
        }
        guard let mapped else { return }
        lock.lock()
        let targets = Array(continuations.values)
        let filtered = deduper.process(mapped)
        lock.unlock()
        guard let filtered else { return }
        for continuation in targets { continuation.yield(filtered) }
    }

    deinit { feed.stop() }
}
