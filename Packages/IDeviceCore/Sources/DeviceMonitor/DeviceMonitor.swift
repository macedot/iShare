/// Device plug/unplug notifications (ADR-4 seam 1).
public enum DeviceEvent: Sendable, Equatable {
    case connected(udid: String)
    case disconnected(udid: String)
}

public protocol DeviceMonitor: Sendable {
    /// Single active consumer: starting a new stream finishes the previous one.
    /// Already-present devices arrive as `.connected` events at stream start.
    func events() -> AsyncStream<DeviceEvent>
}

/// Pure presence-tracking logic: suppresses duplicate connects and disconnects of
/// unknown devices. Extracted so it is unit-testable without the C layer.
public struct DeviceEventDeduper: Sendable {
    private var present: Set<String>

    public init(initiallyPresent: Set<String> = []) {
        present = initiallyPresent
    }

    public var currentlyPresent: Set<String> { present }

    public mutating func process(_ event: DeviceEvent) -> DeviceEvent? {
        switch event {
        case .connected(let udid):
            guard !present.contains(udid) else { return nil }
            present.insert(udid)
            return event
        case .disconnected(let udid):
            guard present.contains(udid) else { return nil }
            present.remove(udid)
            return event
        }
    }
}

import Foundation

/// Single-consumer in-memory monitor for tests and SwiftUI previews, matching
/// `LibIMobileMonitor` semantics: a new stream finishes the previous one.
public final class InMemoryMonitor: DeviceMonitor, @unchecked Sendable {
    private let lock = NSLock()
    // Keyed by stream id: an old stream's onTermination must not clobber the
    // current stream's registration (that was the "silent hang" bug).
    private var continuations: [UUID: AsyncStream<DeviceEvent>.Continuation] = [:]

    public init() {}

    public func events() -> AsyncStream<DeviceEvent> {
        AsyncStream { continuation in
            let id = UUID()
            lock.lock()
            let superseded = Array(continuations.values)
            continuations.removeAll()
            continuations[id] = continuation
            lock.unlock()
            // Finish outside the lock: finish() triggers onTermination synchronously,
            // and onTermination takes the same lock.
            superseded.forEach { $0.finish() }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                lock.lock()
                continuations[id] = nil
                lock.unlock()
            }
        }
    }

    /// Push an event to the live consumer (if any).
    public func emit(_ event: DeviceEvent) {
        lock.lock()
        let targets = Array(continuations.values)
        lock.unlock()
        for target in targets { target.yield(event) }
    }
}
