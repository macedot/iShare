// PROTOTYPE (throwaway — branch spike/afc-probe) — Phase 0.2
// Question it answers: can a minimal Swift binary drive an iPhone over
// libimobiledevice (usbmuxd → lockdown → AFC) unprivileged, with full R/W?
// Verdict gets captured in VERDICT.md; this code is NOT production.

import Foundation
import CVendorStack

func strList(_ list: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> [String] {
    guard let list else { return [] }
    var out: [String] = []
    var i = 0
    while let entry = list[i] {
        out.append(String(cString: entry))
        i += 1
    }
    return out
}

func fail(_ msg: String, _ code: Any) -> Never {
    FileHandle.standardError.write(Data("[probe] FAIL: \(msg) (code \(code))\n".utf8))
    exit(1)
}

// 1. usbmuxd device discovery
var devices: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
var count: Int32 = 0
var ierr = idevice_get_device_list(&devices, &count)
guard ierr == IDEVICE_E_SUCCESS, count > 0, let devices else { fail("no devices via usbmuxd", ierr) }
let udids = strList(devices)
idevice_device_list_free(devices)
print("1. devices via usbmuxd: \(udids)")
let udid = udids[0]

// 2. lockdown handshake (proves trusted pairing)
var device: OpaquePointer? = nil
ierr = idevice_new(&device, udid)
guard ierr == IDEVICE_E_SUCCESS, let device else { fail("idevice_new", ierr) }

var lockdown: OpaquePointer? = nil
var lerr = lockdownd_client_new_with_handshake(device, &lockdown, "ishare-probe")
guard lerr == LOCKDOWN_E_SUCCESS, let lockdown else { fail("lockdown handshake (device trusted?)", lerr) }
var namePtr: UnsafeMutablePointer<CChar>? = nil
lockdownd_get_device_name(lockdown, &namePtr)
print("2. lockdown handshake OK — device: \(namePtr.map { String(cString: $0) } ?? "?")")

// 3. start AFC
var service: UnsafeMutablePointer<lockdownd_service_descriptor>? = nil
lerr = lockdownd_start_service(lockdown, "com.apple.afc", &service)
guard lerr == LOCKDOWN_E_SUCCESS, let service else { fail("start com.apple.afc", lerr) }
var afc: OpaquePointer? = nil
let aerr0 = afc_client_new(device, service, &afc)
guard aerr0 == AFC_E_SUCCESS, let afc else { fail("afc_client_new", aerr0) }
print("3. AFC channel open")

// 4. device info + root listing
var info: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
var aerr = afc_get_device_info(afc, &info)
guard aerr == AFC_E_SUCCESS else { fail("afc_get_device_info", aerr) }
print("4. device info:")
for kv in strList(info) { print("     \(kv)") }

var dirp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
aerr = afc_read_directory(afc, "/", &dirp)
guard aerr == AFC_E_SUCCESS else { fail("read /", aerr) }
print("   / entries (\(strList(dirp).count)): \(strList(dirp).joined(separator: " "))")

// 5. full R/W round-trip in a scratch dir
let root = "/ishare_spike_swift"
afc_remove_path(afc, root) // clear leftover, ignore result
aerr = afc_make_directory(afc, root)
guard aerr == AFC_E_SUCCESS else { fail("make_directory", aerr) }
print("5. mkdir OK")

let payload = "hello from swift probe"
var handle: UInt64 = 0
aerr = afc_file_open(afc, root + "/hello.txt", AFC_FOPEN_WRONLY, &handle)
guard aerr == AFC_E_SUCCESS else { fail("file_open w", aerr) }
var written: UInt32 = 0
let wroteOk = payload.withCString { ptr -> Bool in
    afc_file_write(afc, handle, ptr, UInt32(strlen(ptr)), &written) == AFC_E_SUCCESS
        && Int(written) == payload.utf8.count
}
afc_file_close(afc, handle)
guard wroteOk else { fail("file_write", -1) }
print("   write OK (\(written) bytes)")

aerr = afc_rename_path(afc, root + "/hello.txt", root + "/hello-renamed.txt")
guard aerr == AFC_E_SUCCESS else { fail("rename", aerr) }
print("   rename OK")

var rhandle: UInt64 = 0
aerr = afc_file_open(afc, root + "/hello-renamed.txt", AFC_FOPEN_RDONLY, &rhandle)
guard aerr == AFC_E_SUCCESS else { fail("file_open r", aerr) }
let cap = 4096
let buf = UnsafeMutablePointer<CChar>.allocate(capacity: cap)
defer { buf.deallocate() }
var readN: UInt32 = 0
aerr = afc_file_read(afc, rhandle, buf, UInt32(cap), &readN)
afc_file_close(afc, rhandle)
guard aerr == AFC_E_SUCCESS else { fail("file_read", aerr) }
let back = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(buf).assumingMemoryBound(to: UInt8.self), count: Int(readN)), as: UTF8.self)
guard back == payload else { fail("round-trip mismatch: '\(back)'", -1) }
print("   read-back OK — content matches")

afc_remove_path(afc, root + "/hello-renamed.txt")
aerr = afc_remove_path(afc, root)
guard aerr == AFC_E_SUCCESS else { fail("cleanup rm dir", aerr) }
print("   delete OK — scratch removed")

print("SPIKE VERDICT: Swift → libimobiledevice → AFC full R/W confirmed, unprivileged")
