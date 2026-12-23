import Foundation
import Usbmux

/// Real `DeviceMonitor` backed by usbmuxd. Subscribes lazily on first `events()`
/// call; seeds the stream with the devices already present.
/// Broadcasts to all consumers — two windows subscribing is normal, not a bug.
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
            // Broadcast to every live consumer (multi-window apps call events()
            // more than once); superseding would silence earlier windows.
            continuations[id] = continuation
            deduper = DeviceEventDeduper()
            lock.unlock()

            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                lock.lock()
                continuations[id] = nil
                let last = continuations.isEmpty
                lock.unlock()
                if last { feed.setHandler(nil) }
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
