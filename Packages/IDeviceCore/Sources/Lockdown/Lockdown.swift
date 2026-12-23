import Foundation
import CStack

public enum TrustState: Sendable, Equatable {
    case trusted
    case untrusted
    case unknown
}

public enum LockdownError: Error, Equatable, Sendable {
    case deviceDisconnected
    case untrustedPairing
    case sslError
    case plistError
    case serviceUnavailable(identifier: String)
    case io(String)

    public static func map(_ error: lockdownd_error_t, serviceIdentifier: String? = nil) -> LockdownError {
        switch error {
        case LOCKDOWN_E_PAIRING_DIALOG_RESPONSE_PENDING, LOCKDOWN_E_USER_DENIED_PAIRING,
             LOCKDOWN_E_MISSING_PAIR_RECORD, LOCKDOWN_E_INVALID_HOST_ID, LOCKDOWN_E_MISSING_HOST_ID,
             LOCKDOWN_E_PASSWORD_PROTECTED, LOCKDOWN_E_PAIRING_PROHIBITED_OVER_THIS_CONNECTION:
            return .untrustedPairing
        case LOCKDOWN_E_MUX_ERROR:
            return .deviceDisconnected
        case LOCKDOWN_E_SSL_ERROR:
            return .sslError
        case LOCKDOWN_E_PLIST_ERROR, LOCKDOWN_E_DICT_ERROR, LOCKDOWN_E_INVALID_RESPONSE:
            return .plistError
        case LOCKDOWN_E_INVALID_SERVICE, LOCKDOWN_E_MISSING_SERVICE, LOCKDOWN_E_SERVICE_PROHIBITED,
             LOCKDOWN_E_SERVICE_LIMIT, LOCKDOWN_E_MISSING_VALUE:
            return .serviceUnavailable(identifier: serviceIdentifier ?? "")
        case LOCKDOWN_E_SUCCESS:
            return .io("success reported as error")
        default:
            return .io("lockdown error \(error.rawValue)")
        }
    }
}

/// Owns an `idevice_t` handle (thread-confined to the owner's serial context).
public final class IDevice: @unchecked Sendable {
    public let udid: String
    public let raw: OpaquePointer

    public init(udid: String) throws {
        self.udid = udid
        var pointer: OpaquePointer? = nil
        // Include Wi-Fi (network) attach: default lookup is USB-only, which is why
        // the app lost the device whenever the cable was unplugged.
        let options = idevice_options(rawValue: IDEVICE_LOOKUP_USBMUX.rawValue | IDEVICE_LOOKUP_NETWORK.rawValue)
        let error = idevice_new_with_options(&pointer, udid, options)
        guard error == IDEVICE_E_SUCCESS, let pointer else {
            throw LockdownError.deviceDisconnected
        }
        raw = pointer
    }

    deinit { idevice_free(raw) }
}

/// Lockdown session wrapper. Short-lived; used for trust checks, device facts,
/// and starting services (the service socket then outlives this client — the
/// channel keeps the client alive until teardown).
public actor LockdownClient {
    // `nonisolated(unsafe)`: the actor is the sole owner; deinit (nonisolated) frees
    // the handle after all isolated access has ended.
    nonisolated(unsafe) private var client: OpaquePointer?

    public init(device: IDevice, label: String = "iShare") throws {
        var c: OpaquePointer? = nil
        let error = lockdownd_client_new_with_handshake(device.raw, &c, label)
        guard error == LOCKDOWN_E_SUCCESS, let c else { throw LockdownError.map(error) }
        client = c
    }

    public func deviceName() throws -> String {
        guard let client else { throw LockdownError.deviceDisconnected }
        var name: UnsafeMutablePointer<CChar>? = nil
        let error = lockdownd_get_device_name(client, &name)
        guard error == LOCKDOWN_E_SUCCESS else { throw LockdownError.map(error) }
        defer { free(name) }
        guard let name else { throw LockdownError.io("device name missing") }
        return String(cString: name)
    }

    /// String value from lockdown, e.g. `ProductVersion` (domain `nil`).
    public func string(key: String, domain: String? = nil) throws -> String? {
        guard let client else { throw LockdownError.deviceDisconnected }
        var node: plist_t? = nil
        let error = lockdownd_get_value(client, domain, key, &node)
        guard error == LOCKDOWN_E_SUCCESS else { throw LockdownError.map(error) }
        defer { if let node { plist_free(node) } }
        guard let node else { return nil }
        var value: UnsafeMutablePointer<CChar>? = nil
        plist_get_string_val(node, &value)
        defer { free(value) }
        return value.map { String(cString: $0) }
    }

    /// Starts a service and returns the raw lockdown descriptor (caller must use
    /// it synchronously, e.g. to construct the service client).
    public func startService(_ identifier: String) throws -> UnsafeMutablePointer<lockdownd_service_descriptor> {
        guard let client else { throw LockdownError.deviceDisconnected }
        var service: UnsafeMutablePointer<lockdownd_service_descriptor>? = nil
        let error = lockdownd_start_service(client, identifier, &service)
        guard error == LOCKDOWN_E_SUCCESS, let service else {
            throw LockdownError.map(error, serviceIdentifier: identifier)
        }
        return service
    }

    deinit {
        if let client { lockdownd_client_free(client) }
    }
}

public enum LockdownProbe {
    /// Lightweight trust check: attempts a handshake and maps the outcome.
    public static func trustState(of device: IDevice) -> TrustState {
        do {
            _ = try LockdownClient(device: device)
            return .trusted
        } catch LockdownError.untrustedPairing {
            return .untrusted
        } catch LockdownError.deviceDisconnected {
            return .unknown
        } catch {
            return .unknown
        }
    }
}
