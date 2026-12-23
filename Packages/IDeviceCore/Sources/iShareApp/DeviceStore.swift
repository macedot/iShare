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

/// Owns device discovery and the open channels (media root + one app root).
@MainActor
final class DeviceStore: ObservableObject {
    @Published var devices: [String] = []
    @Published var state: ConnectionState = .noDevice
    @Published var deviceName: String?
    @Published var deviceInfo: DeviceInfo?
    /// File-Sharing apps (sidebar Apps section).
    @Published var apps: [InstalledApp] = []
    @Published var appsLoading = false

    /// The media-root channel; non-nil whenever `state == .connected`.
    private(set) var channel: LibIMobileChannel?
    private(set) var connectedUDID: String?
    /// Last UDID seen — kept after disconnect so operations can self-heal.
    private var lastUDID: String?
    /// The device the user last used; wins over other simultaneously present
    /// devices (Wi-Fi puts several iPhones/iPads on usbmuxd at once).
    private var preferredUDID: String? {
        get { UserDefaults.standard.string(forKey: "preferredUDID") }
        set { UserDefaults.standard.set(newValue, forKey: "preferredUDID") }
    }

    /// At most one app-container channel at a time (reopened when the user
    /// picks a different app).
    private var appChannel: LibIMobileChannel?
    private var appChannelBundle: String?
    /// In-flight app channel opens, coalesced: clicking an app fires several
    /// onChange-driven updates at once, and the device rejects parallel
    /// house_arrest sessions for the same app.
    private var appChannelInFlight: [String: Task<LibIMobileChannel?, Error>] = [:]

    private let monitor: DeviceMonitor = LibIMobileMonitor()
    private var monitorTask: Task<Void, Never>?

    /// Idempotent: a second window's onAppear must not restart the monitor loop.
    private var started = false
    func start() {
        guard !started else { return }
        started = true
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
            lastUDID = udid
            if !devices.contains(udid) { devices.append(udid) }
            // Already serving another device? Don't flip on background attach
            // events (iPads/other iPhones also broadcast over Wi-Fi).
            guard state != .connected, connectedUDID == nil else { return }
            if let preferred = preferredUDID {
                // Skip non-preferred devices; if the preferred one hasn't shown up
                // within 3s, fall back to whichever device triggered this event.
                guard udid == preferred else {
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(3))
                        guard let self, self.state != .connected, self.connectedUDID == nil,
                              self.devices.contains(udid) else { return }
                        await self.connect(udid: udid)
                    }
                    return
                }
            }
            Task { await connect(udid: udid) }
        case .disconnected(let udid):
            devices.removeAll { $0 == udid }
            if channel != nil, devices.isEmpty {
                Task { await dropChannels() }
                deviceName = nil
                deviceInfo = nil
                apps = []
                state = .noDevice
            }
        }
    }

    /// Retries because the first handshake after replug often races device
    /// readiness and fails with a transient deviceDisconnected.
    func connect(udid: String) async {
        state = .connecting
        for attempt in 1...6 {
            do {
                let channel = try await LibIMobileChannel.connect(udid: udid)
                await finishConnect(channel: channel, udid: udid)
                return
            } catch DeviceFileError.untrustedPairing, LockdownError.untrustedPairing {
                state = .untrusted
                return
            } catch {
                guard attempt < 6 else {
                    state = .failed(String(describing: error))
                    return
                }
                try? await Task.sleep(for: .milliseconds(400 * attempt))
            }
        }
    }

    /// Reconnects from a failed/no-device state when a device was seen before.
    func ensureConnected() async {
        guard lastUDID != nil, state != .connected, state != .connecting else { return }
        await connect(udid: lastUDID!)
    }

    private func finishConnect(channel: LibIMobileChannel, udid: String) async {
        do {
            self.channel = channel
            connectedUDID = udid
            preferredUDID = udid
            let client = try LockdownClient(device: IDevice(udid: udid))
            deviceName = (try? await client.deviceName()) ?? udid
            deviceInfo = try? await channel.deviceInfo()
            state = .connected
            await loadApps()
        } catch DeviceFileError.untrustedPairing, LockdownError.untrustedPairing {
            state = .untrusted
        } catch {
            state = .failed(String(describing: error))
        }
    }

    /// The channel matching the requested root. App channels are opened on
    /// demand, coalesced while opening, and reused while the same app is
    /// browsed. Throws the typed open error (e.g. `.appContainerRejected`) so
    /// the UI can explain it.
    func channel(for root: Root) async throws -> LibIMobileChannel? {
        await ensureConnected()
        switch root {
        case .media:
            return channel
        case .app(let bundleID):
            if bundleID == appChannelBundle, let appChannel { return appChannel }
            if let inFlight = appChannelInFlight[bundleID] {
                return try await inFlight.value
            }
            if let old = appChannel { try? await old.close() }
            appChannel = nil
            appChannelBundle = bundleID
            guard let udid = connectedUDID else { return nil }
            let task = Task { [weak self] () throws -> LibIMobileChannel? in
                guard let self else { return nil }
                let opened = try await LibIMobileChannel.connect(
                    udid: udid, root: .app(bundleID: bundleID))
                self.appChannel = opened
                return opened
            }
            appChannelInFlight[bundleID] = task
            defer { appChannelInFlight[bundleID] = nil }
            return try await task.value
        }
    }

    private func dropChannels() async {
        appChannelInFlight.removeAll()
        try? await appChannel?.close()
        appChannel = nil
        appChannelBundle = nil
        try? await channel?.close()
        channel = nil
        connectedUDID = nil
    }

    private func loadApps() async {
        guard let udid = connectedUDID ?? lastUDID, !appsLoading else { return }
        appsLoading = true
        defer { appsLoading = false }
        do {
            apps = try await AppCenter.userApps(device: IDevice(udid: udid))
        } catch {
            apps = []
        }
    }

    var statusText: String {
        switch state {
        case .noDevice: return "No device connected — plug in your iPhone"
        case .connecting: return "Connecting…"
        case .connected:
            var parts = [deviceName ?? "Device"]
            if connectedUDID != nil, Usbmux.deviceList().first(where: { $0.udid == connectedUDID })?.connectionType == .network {
                parts.append("Wi-Fi")
            }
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
