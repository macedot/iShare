import Foundation
import CStack

public enum UsbmuxConnectionType: Sendable, Equatable {
    case usb
    case network
    case unknown(UInt32)

    static func from(_ raw: usbmux_connection_type) -> UsbmuxConnectionType {
        if raw == CONNECTION_TYPE_USB { return .usb }
        if raw == CONNECTION_TYPE_NETWORK { return .network }
        return .unknown(raw.rawValue)
    }
}

public struct UsbmuxDeviceInfo: Sendable, Equatable {
    public let udid: String
    public let connectionType: UsbmuxConnectionType

    public init(udid: String, connectionType: UsbmuxConnectionType) {
        self.udid = udid
        self.connectionType = connectionType
    }

    init(from raw: usbmuxd_device_info_t) {
        self.udid = Self.udidString(raw.udid)
        self.connectionType = UsbmuxConnectionType.from(raw.conn_type)
    }

    /// `udid` imports as a 44-element CChar tuple; read it as bytes until NUL.
    static func udidString(_ udid: (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                                 CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                                 CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                                 CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                                 CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                                 CChar, CChar, CChar, CChar)) -> String {
        withUnsafeBytes(of: udid) { raw in
            let bytes = raw.prefix(while: { $0 != 0 })
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}

public enum UsbmuxEventKind: Sendable, Equatable {
    case deviceAdd
    case deviceRemove
    case devicePaired
}

public struct UsbmuxEvent: Sendable, Equatable {
    public let kind: UsbmuxEventKind
    public let device: UsbmuxDeviceInfo

    public init(kind: UsbmuxEventKind, device: UsbmuxDeviceInfo) {
        self.kind = kind
        self.device = device
    }
}

public enum Usbmux {
    /// Snapshot of the devices usbmuxd currently knows about.
    public static func deviceList() -> [UsbmuxDeviceInfo] {
        var list: UnsafeMutablePointer<usbmuxd_device_info_t>? = nil
        let count = usbmuxd_get_device_list(&list)
        guard count >= 0, list != nil else { return [] }
        defer { usbmuxd_device_list_free(&list) }
        var out: [UsbmuxDeviceInfo] = []
        var p = list!
        // The list is terminated by a zeroed entry (handle == 0).
        while p.pointee.handle != 0 {
            out.append(UsbmuxDeviceInfo(from: p.pointee))
            p += 1
        }
        return out
    }
}

/// Bridges the usbmuxd event-callback thread into Swift callables.
/// The subscription is process-global (usbmuxd legacy API); one feed per monitor.
public final class UsbmuxEventFeed: @unchecked Sendable {
    public typealias Handler = @Sendable (UsbmuxEvent) -> Void

    private let lock = NSLock()
    private var handler: Handler?
    private var subscribed = false

    public init() {}

    public func setHandler(_ handler: Handler?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    public func start() {
        lock.lock()
        guard !subscribed else { lock.unlock(); return }
        subscribed = true
        lock.unlock()

        let opaque = Unmanaged.passUnretained(self).toOpaque()
        let rc = usbmuxd_subscribe({ eventPtr, userData in
            guard let eventPtr, let userData else { return }
            let feed = Unmanaged<UsbmuxEventFeed>.fromOpaque(userData).takeUnretainedValue()
            let raw = eventPtr.pointee
            let kind: UsbmuxEventKind
            switch UInt32(bitPattern: raw.event) {
            case UE_DEVICE_ADD.rawValue: kind = .deviceAdd
            case UE_DEVICE_REMOVE.rawValue: kind = .deviceRemove
            case UE_DEVICE_PAIRED.rawValue: kind = .devicePaired
            default: return
            }
            let event = UsbmuxEvent(kind: kind, device: UsbmuxDeviceInfo(from: raw.device))
            feed.dispatch(event)
        }, opaque)
        if rc != 0 {
            lock.lock()
            subscribed = false
            lock.unlock()
        }
    }

    public func stop() {
        lock.lock()
        guard subscribed else { lock.unlock(); return }
        subscribed = false
        handler = nil
        lock.unlock()
        usbmuxd_unsubscribe()
    }

    private func dispatch(_ event: UsbmuxEvent) {
        lock.lock()
        let handler = handler
        lock.unlock()
        handler?(event)
    }

    deinit { stop() }
}
