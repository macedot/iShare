# Spike verdict — Swift AFC probe (Phase 0.2)

**Question.** Can a minimal Swift binary drive an iPhone unprivileged through
usbmuxd → lockdown → AFC, with full read/write?

**Verdict: YES** — 2026-12-22, real device "Tmac Phone" (iPhone16,2 / iOS 27.2, USB @ 480 Mbps).

## Evidence (all from this dir, one command: `./build.sh`)

1. `idevice_get_device_list` → `["00008130-001C78EC18EB8D3A"]`
2. `lockdownd_client_new_with_handshake` OK (trusted pair) — device name "Tmac Phone"
3. `lockdownd_start_service("com.apple.afc")` + `afc_client_new` OK
4. `afc_get_device_info`: iPhone16,2 · FSFreeBytes ≈ 286 GB · FSBlockSize 4096
5. `afc_read_directory("/")`: 21 entries — DCIM, Downloads, Recordings, Books, Music, iTunes_Control, PhotoData, PublicStaging …
6. R/W round-trip in `/ishare_spike_swift`: mkdir → write (22 B) → rename → read-back **byte-identical** → delete. Exit 0.

Run it: `./build.sh` (compiles `probe.swift` and runs it; needs the phone plugged + trusted).

## Decisions this settles

- **ADR-2 confirmed** — vendored libimobiledevice (Option B) is viable end to end.
- **Interop pattern proven**: `module.modulemap` (`CVendorStack`) over Homebrew
  headers/dylibs: `-I . -Xcc -I/opt/homebrew/include -L /opt/homebrew/lib` +
  `-Xlinker -rpath`. Phase 1 moves this into the SwiftPM package
  (system-library target for dev, vendored sources for release bundling).
- Distinct error enums (`idevice_error_t` / `lockdownd_error_t` / `afc_error_t`) map
  cleanly onto the planned typed `DeviceFileError` (ADR-5).
- Gotchas learned (carry into Phase 1): lockdown/afc declarations live in separate
  headers (`lockdown.h`, `afc.h`); usbmuxd header is top-level `usbmuxd.h`;
  imported C enums are structs, not Int32; `afc_client_t` is OpaquePointer but
  `lockdownd_service_descriptor_t` is a typed pointer.

**Throwaway notice** — `probe.swift` is prototype-grade; do NOT import it into the app.
Committed on branch `spike/afc-probe` per the prototype skill.
