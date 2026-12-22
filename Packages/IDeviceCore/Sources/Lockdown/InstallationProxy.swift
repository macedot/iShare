import Foundation
import CStack

/// One installed user app on the device.
public struct InstalledApp: Sendable, Equatable, Identifiable {
    public let bundleID: String
    public let name: String
    /// `true` = app enables File Sharing (container reachable via house_arrest);
    /// `nil` = device did not report the attribute.
    public let fileSharing: Bool?
    public var id: String { bundleID }

    init(bundleID: String, name: String, fileSharing: Bool?) {
        self.bundleID = bundleID
        self.name = name
        self.fileSharing = fileSharing
    }
}

/// Lists installed user apps via the installation_proxy service (Phase 5,
/// pulled forward: sidebar Apps section).
public enum AppCenter {
    /// All user-installed apps. When the device reports `UIFileSharingEnabled`
    /// in browse results, only File-Sharing apps are returned; otherwise every
    /// user app is returned (eligibility is then probed per app on click).
    public static func userApps(
        device: IDevice, label: String = "iShare"
    ) async throws -> [InstalledApp] {
        var lockdown: OpaquePointer? = nil
        let lockdownError = lockdownd_client_new_with_handshake(device.raw, &lockdown, label)
        guard lockdownError == LOCKDOWN_E_SUCCESS, let lockdown else {
            throw LockdownError.map(lockdownError)
        }
        defer { lockdownd_client_free(lockdown) }

        var service: UnsafeMutablePointer<lockdownd_service_descriptor>? = nil
        let serviceError = lockdownd_start_service(
            lockdown, "com.apple.mobile.installation_proxy", &service)
        guard serviceError == LOCKDOWN_E_SUCCESS, let service else {
            throw LockdownError.map(serviceError,
                                    serviceIdentifier: "com.apple.mobile.installation_proxy")
        }

        var client: OpaquePointer? = nil
        let clientError = instproxy_client_new(device.raw, service, &client)
        guard clientError == INSTPROXY_E_SUCCESS, let client else {
            throw LockdownError.io("instproxy_client_new (\(clientError.rawValue))")
        }
        defer { instproxy_client_free(client) }

        // Full metadata browse: a restricted ReturnAttributes request does NOT
        // include UIFileSharingEnabled on current iOS, and that flag is exactly
        // what filters File-Sharing apps.
        let options = plist_new_dict()
        defer { plist_free(options) }
        plist_dict_set_item(options, "ApplicationType", plist_new_string("User"))

        var result: plist_t? = nil
        let browseError = instproxy_browse(client, options, &result)
        guard browseError == INSTPROXY_E_SUCCESS, let result else {
            throw LockdownError.io("instproxy_browse (\(browseError.rawValue))")
        }
        defer { plist_free(result) }

        var all: [InstalledApp] = []
        var sawAttribute = false
        let count = plist_array_get_size(result)
        for index in 0..<count {
            let node = plist_array_get_item(result, index)
            guard let bundleID = plistString(plist_dict_get_item(node, "CFBundleIdentifier")) else {
                continue
            }
            let name = plistString(plist_dict_get_item(node, "CFBundleDisplayName"))
                ?? plistString(plist_dict_get_item(node, "CFBundleName"))
                ?? bundleID
            var fileSharing: Bool? = nil
            if let flag = plist_dict_get_item(node, "UIFileSharingEnabled") {
                sawAttribute = true
                var value: UInt8 = 0
                plist_get_bool_val(flag, &value)
                fileSharing = value != 0
            }
            all.append(InstalledApp(bundleID: bundleID, name: name, fileSharing: fileSharing))
        }

        if sawAttribute {
            return all.filter { $0.fileSharing == true }
        }
        return all
    }

    private static func plistString(_ node: plist_t?) -> String? {
        guard let node else { return nil }
        var value: UnsafeMutablePointer<CChar>? = nil
        plist_get_string_val(node, &value)
        defer { free(value) }
        return value.map { String(cString: $0) }
    }
}
