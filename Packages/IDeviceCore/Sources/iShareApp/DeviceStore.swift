import SwiftUI
import DeviceMonitor
import Lockdown
import FileChannel
import Usbmux

enum ConnectionState: Equatable {
    case noDevice
    case connecting
    case connected
    case untrusted
    case failed(String)
}

/// Owns device discovery and the media-root channel (Phase 2 scope: one
/// device, media root only; app roots arrive with Phase 5).
@MainActor
final class DeviceStore: ObservableObject {
    @Published var devices: [String] = []
    @Published var state: ConnectionState = .noDevice
    @Published var deviceName: String?
    @Published var deviceInfo: DeviceInfo?
    /// Non-nil whenever `state == .connected`.
    private(set) var channel: LibIMobileChannel?

    private let monitor: DeviceMonitor = LibIMobileMonitor()
    private var monitorTask: Task<Void, Never>?

    func start() {
        guard monitorTask == nil else { return }
        monitorTask = Task { [weak self] in
            guard let self else { return }
            // The store lives for the app's lifetime; holding it for the
            // monitor stream is intended.
            for await event in self.monitor.events() {
                self.handle(event)
            }
        }
    }

    private func handle(_ event: DeviceEvent) {
        switch event {
        case .connected(let udid):
            if !devices.contains(udid) { devices.append(udid) }
            Task { await connect(udid: udid) }
        case .disconnected(let udid):
            devices.removeAll { $0 == udid }
            if channel != nil, devices.isEmpty {
                channel = nil
                deviceName = nil
                deviceInfo = nil
                state = .noDevice
            }
        }
    }

    func connect(udid: String) async {
        state = .connecting
        do {
            let channel = try await LibIMobileChannel.connect(udid: udid)
            self.channel = channel
            let client = try LockdownClient(device: IDevice(udid: udid))
            deviceName = (try? await client.deviceName()) ?? udid
            deviceInfo = try? await channel.deviceInfo()
            state = .connected
        } catch DeviceFileError.untrustedPairing, LockdownError.untrustedPairing {
            state = .untrusted
        } catch {
            state = .failed(String(describing: error))
        }
    }

    var statusText: String {
        switch state {
        case .noDevice: return "No device connected — plug in your iPhone"
        case .connecting: return "Connecting…"
        case .connected:
            var parts = [deviceName ?? "Device"]
            if let info = deviceInfo {
                if let free = info.freeBytes, let total = info.totalBytes {
                    parts.append("\(ByteCountFormatter.string(fromByteCount: free)) free of \(ByteCountFormatter.string(fromByteCount: total))")
                }
            }
            return parts.joined(separator: " · ")
        case .untrusted: return "Device is not trusted — unlock it and tap Trust"
        case .failed(let message): return "Connection failed: \(message)"
        }
    }
}

extension ByteCountFormatter {
    static func string(fromByteCount bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}
