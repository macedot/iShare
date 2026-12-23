# PLAN.md — iShare: a Mac-native iPhone file manager

> Goal: a Finder-like macOS app that talks to a connected iPhone over USB/Wi-Fi and can
> browse, copy, move, rename, delete, and create files — with the minimum number of
> dependencies, built incrementally with tiny commits, using the installed mattpocock skills.

**Status:** **Phase 2 first cut ✅ — app shell builds, runs, browses the real device (visual check pending user). Next: Phase 4 (Finder UX).**
**Date:** 2026-12-22 · **Machine:** macOS 26.7.5 (arm64), Xcode 27.3 active · device stack via brew · iPhone **paired over USB** ✅ (Tmac Phone, iPhone16,2, iOS 27.2) — see §11.

---

## 1. Problem statement & MVP scope

Finder can only show photos via Image Capture; there is no first-party way to manage the
iPhone's file surface. iMazing does this but is heavy and commercial. iShare is a small,
fast, native replacement for the **file-management** slice of iMazing.

**MVP = all of these, end to end:**

| # | Capability | Detail |
|---|------------|--------|
| 1 | Detect device | USB plug/unplug and Wi-Fi-connected devices appear/disappear live |
| 2 | Trust pairing | Trigger/verify the iPhone trust dialog; clear "untrusted" state in UI |
| 3 | Browse | Finder-style list/grid of the device's media sandbox; nested folders; thousands of entries without lag |
| 4 | Copy out | iPhone → Mac (drag to Finder, Export…, ⌘C/⌘V), streamed, with progress + cancel |
| 5 | Copy in | Mac → iPhone (drag in, Import…, paste), streamed, with progress + cancel |
| 6 | Move | Within the device sandbox (rename-based, instant); cross-root move = copy + delete |
| 7 | Rename | Inline (double-click / Return), conflict-checked |
| 8 | Delete | File or folder (recursive), with confirmation |
| 9 | Create | New folder (MVP); new empty file (context menu, cheap to add) |
| 10 | Preview | Quick Look on Space/double-click (HEIC, JPEG, MOV, MP4, PDF, text) |
| 11 | App containers | Browse sandboxes of apps that enable File Sharing (house_arrest) |
| 12 | Status | Device name, iOS version, USB/Wi-Fi, free/total space, transfer progress |

**Non-goals (MVP)** — see §14 for the full list and Phase 7 for the roadmap beyond.

---

## 2. Reality check: what an iPhone exposes to a Mac (no jailbreak)

This determines every capability boundary. A stock iOS device, over a trusted pairing,
exposes **three windows** — nothing more:

| Window | Mechanism | Visible content | R/W? |
|--------|-----------|-----------------|------|
| **Media sandbox (AFC)** | `com.apple.afc` service | `/DCIM` (on-device photos/videos), `/Downloads` (Safari), `/Recordings` (Voice Memos), `/Books`, `/Podcasts`, `/MobileDocuments`, `/iTunes_Media`, plus whatever folders exist | full R/W |
| **App sandboxes (house_arrest)** | `com.apple.mobile.house_arrest` → per-app AFC | Only apps with `UIFileSharingEnabled=YES` in their Info.plist (VLC, GarageBand exports, etc.); each app's `Documents`/`Inbox` | full R/W |
| **Camera (ImageCaptureCore)** | Apple framework `ImageCaptureCore` | Photo/video library as a camera device | download; delete usually possible; no upload |

Hard walls (documented so we never chase them):

- **Full filesystem / other apps' data** — only visible via **backup parsing** (iMazing's deep features) or jailbreak AFC2. Out of MVP; backup-based access is Phase 7.
- **iCloud-optimized photos** — absent from `/DCIM` until downloaded to the device. UI must say so rather than look broken.
- **Music library** — files are readable under `/iTunes_Media` via plain AFC browse, but there is no playlist/metadata API without backup parsing.

Everything in the MVP lives inside these windows. Nothing in the plan needs private Apple APIs or a jailbreak.

---

## 3. Technology decisions

### ADR-1 — Language, UI, OS target

- **Swift 6** (strict concurrency), **SwiftUI** shell + AppKit where SwiftUI has no answer
  (`NSFilePromiseProvider` drag-out, `QLPreviewView`, pasteboard).
- **Minimum macOS 15**, developed/tested on this Mac (macOS 26.7). Rationale: boring,
  fully supported APIs; this is a personal/Dev-ID tool, not an App Store product.
- **Distribution: Developer ID + notarized DMG.** App Store is **not viable** — sandboxed
  apps cannot talk to `/var/run/usbmuxd`. If no paid Apple Developer account, run local
  ad-hoc-signed builds (works fine on this machine); notarization is only needed to share the DMG.

### ADR-2 — Device stack: vendored libimobiledevice (Option B)  ✅ chosen

| Option | Deps at runtime | Effort | Risk | Verdict |
|--------|-----------------|--------|------|---------|
| A. Homebrew dylibs | brew installed | days | deployment breaks on clean Mac | dev-only |
| **B. Vendored C stack, bundled dylibs** | **none** | weeks | iOS-update churn (upstream handles) | **MVP** |
| C. Pure Swift (hand-rolled usbmuxd + lockdown TLS + AFC) | none | months | pairing/TLS edge cases live here; highest risk | Phase 7 experiment |
| D. Apple's private `MobileDevice.framework` | none | weeks | private API, breaks across macOS versions, undocumented | rejected |

**Phase 0 spike confirmed this choice** (Swift+C modulemap interop proven on-device — see progress log).
Option B: vendor **libplist 2.8.1**, **libusbmuxd 2.1.1**, **libimobiledevice 1.4.0**
(latest releases as of 2025-10/06; re-pin at Phase 0). Dev builds link Homebrew copies;
release bundles the three dylibs into `Contents/Frameworks` (script in Phase 6) — a
clean machine needs nothing installed. Licenses: LGPL-2.1 → keep **dynamic** linking in
the bundle (no static-link obligations).

Swift layer: **zero third-party Swift packages.** System frameworks only: SwiftUI, AppKit,
QuickLook, ImageCaptureCore (Phase 7), Network, UniformTypeIdentifiers.

### ADR-3 — Concurrency model

- One **actor per AFC connection** (serializes wire traffic — AFC is a synchronous request/response protocol).
- `AsyncStream` for device plug/unplug events; `AsyncThrowingStream` for file reads.
- All UI state on `@MainActor` (`DeviceStore` is the single observable object).
- Transfers run on a dedicated serial queue actor (`TransferEngine`) with structured cancellation.

### ADR-4 — Testing seams (pre-agreed, per the `tdd` skill)

Tests live **only** at these three seams; nothing tests C internals or view internals:

1. **`DeviceMonitor`** — device events stream.
2. **`FileChannel`** — all file ops, one instance per root. Two adapters:
   - `LibIMobileChannel` — real, C-backed, thin. Verified by **opt-in device integration tests** (`ISHARE_INTEGRATION=1`), never by unit tests.
   - `InMemoryChannel` — in-memory fake with identical semantics (including error modes). Drives **all** unit tests of engine/UI-adjacent logic.
3. **`TransferEngine`** — orchestration, progress, cancellation, conflicts.

Justification: ~90% of user-visible behavior (batching, conflicts, recursion, progress,
undo, error mapping) is Swift logic → unit-tested via `InMemoryChannel`. The thin C
wrapper can't be meaningfully tested without hardware → integration tests + manual checklist.

### ADR-5 — Errors are typed Swift, never raw C codes

`FileChannel` throws `DeviceFileError` (`.notFound`, `.isDirectory`, `.directoryNotEmpty`,
`.permissionDenied`, `.noSpaceLeft`, `.exists`, `.deviceDisconnected`, `.untrusted`, …).
One mapping table from `afc_error_t` / lockdown errors lives inside `LibIMobileChannel`
(transcribed from the vendored `afc.h` during Phase 1, with a unit test asserting the
enum↔symbol table compiles against the pinned header).

---

## 4. Domain language (draft — formalized into `CONTEXT.md` in Phase 1, per `domain-modeling`)

| Term | Meaning |
|------|---------|
| **Device** | One physical iPhone/iPad, identified by UDID |
| **Pairing** | The trusted relationship between this Mac and a Device (system-managed via usbmuxd) |
| **Root** | A top-level file-access window on a Device: `.media` (AFC) or `.app(bundleID)` (house_arrest) |
| **Channel** | An open AFC connection to one Root; all file ops flow through it |
| **Entry** | One name in a listing: path, kind (file/dir), size, mtime |
| **VendContainer** | The per-app sandbox AFC root created by house_arrest |
| **Transfer** | A queued operation (copy in/out, move, delete, create) with progress and cancellation |
| **Conflict** | Destination already exists — resolved by policy: `ask` / `overwrite` / `keepBoth` / `skip` |

---

## 5. Architecture

```mermaid
flowchart LR
  UI[SwiftUI views<br/>Finder-like] --> Store[DeviceStore<br/>@MainActor]
  Store --> Monitor[DeviceMonitor seam<br/>device events]
  Store --> Engine[TransferEngine actor<br/>queue · progress · cancel · conflicts]
  Engine --> Media[FileChannel .media<br/>AFC]
  Engine --> Apps[FileChannel .app<br/>house_arrest]
  Media --> LM[Lockdown<br/>start-service]
  Apps --> LM
  LM --> UM[Usbmux<br/>connect · pair · events]
  UM --> S[(/var/run/usbmuxd)]
  S --> Dev[iPhone · USB / Wi-Fi]
```

### Module map (target repo layout)

```
ishare/
├── PLAN.md                          ← this file
├── CONTEXT.md                       ← domain glossary (Phase 1, per domain-modeling)
├── App/                             ← Xcode project (app target, SwiftUI)
│   ├── iShareApp.swift
│   ├── Views/  Sidebar · FileBrowser · Toolbar · StatusBar · TransferPopover · RenameField
│   └── AppKit/  DragOutProvider · QuickLookPanel · Pasteboard
├── Packages/
│   └── IDeviceCore/                 ← SwiftPM package (all seams + engine)
│       ├── Sources/DeviceMonitor/   ← usbmuxd events, trust state
│       ├── Sources/FileChannel/     ← protocol, Entry, errors, LibIMobileChannel, InMemoryChannel
│       ├── Sources/Lockdown/
│       ├── Sources/Usbmux/
│       ├── Sources/TransferEngine/  ← ops, conflict policy, progress
│       ├── Sources/CHelpers/        ← module map over vendored C libs
│       └── Tests/IDeviceCoreTests/  ← unit tests at the 3 seams (InMemoryChannel)
├── Vendor/                          ← git submodules, pinned tags
│   ├── libplist/        (2.8.1)
│   ├── libusbmuxd/      (2.1.1)
│   └── libimobiledevice/(1.4.0)
├── scripts/
│   ├── build-vendor.sh              ← build the 3 dylibs for the bundle
│   └── run-integration.sh           ← gated real-device tests
└── prototype/
    └── afc-probe/                   ← Phase 0 spike (throwaway branch)
```

### Interface sketches (the seams)

```swift
// Seam 1 — device discovery
protocol DeviceMonitor: Sendable {
    func events() -> AsyncStream<DeviceEvent>   // .connected(udid), .disconnected(udid)
    func trustState(of udid: String) async -> TrustState  // .trusted / .untrusted / .unknown
}

// Seam 2 — file access (one instance per Root; actor-isolated internally)
protocol FileChannel: Sendable {
    func list(_ path: String) async throws -> [Entry]          // sorted by caller's choice
    func info(_ path: String) async throws -> EntryInfo         // size, mtime, kind
    func read(_ path: String) -> AsyncThrowingStream<Data>      // chunked (≤1 MiB)
    func writer(_ path: String) -> AsyncThrowingStream<FileWriteEvent>  // open → sink → close
    func makeDirectory(_ path: String) async throws
    func remove(_ path: String) async throws                    // single entry; recursion = engine
    func rename(_ from: String, to: String) async throws        // also "move" within a root
    func deviceInfo() async throws -> DeviceInfo                // model, free/total bytes
}

// Seam 3 — orchestration
actor TransferEngine {
    func enqueue(_ op: TransferOperation) -> TransferHandle     // @MainActor progress, cancel()
    func entries(in root: Root, path: String) async throws -> [Entry]
    func createFolder(in root: Root, path: String) async throws
    func delete(_ paths: [EntryPath], policy: ConfirmPolicy) -> TransferHandle
    func move(_ sources: [EntryPath], to dest: FolderPath) -> TransferHandle
}
```

Design notes (codebase-design vocabulary):

- `FileChannel` is a **deep module**: tiny interface, hides wire protocol, chunking,
  C memory management, error mapping, and connection lifecycle.
- `TransferEngine` owns recursion, batching, conflict policy, progress aggregation —
  callers never walk directories themselves.
- One adapter per seam today (`LibIMobileChannel`, `InMemoryChannel`) — two adapters make
  each seam **real**, not hypothetical.

---

## 6. Protocol quick reference (for implementers)

We drive the C API, not the wire — but the fakes and debugging need the shape:

- **usbmuxd**: local Unix socket `/var/run/usbmuxd`. Legacy binary messages (16-byte header:
  length, version, message type, tag — little-endian) and plist-based messages (type 8).
  Key message kinds: `Listen`, `Connect` (to a device port), `DeviceAdd`/`DeviceRemove`,
  `Pair`/`ValidatePair`/`GetPairRecord`. Exact type IDs and payload structs: transcribe from
  vendored `libusbmuxd` headers in Phase 1; the Swift `Usbmux` module is a thin wrapper over
  `libusbmuxd`, so hand-rolling is only needed for Option C.
- **lockdown**: device service on port 62078 reached via usbmux `Connect`; plist-over-TLS
  session using the system pair record; `StartService` requests launch a service
  (e.g. `RequestService "com.apple.afc"`) and return the port to connect to.
- **AFC** (`com.apple.afc`): 12-byte header (magic `CFA6LPAA`, op code, payload length),
  then op-specific plist/data payloads. Ops used by MVP: `ListDir`, `GetFileInfo`,
  `Open/Read/Write/Close`, `MakeDir`, `RemovePath`, `RenamePath` (= move), `Truncate`,
  `GetDeviceInfo`. Client loopbacks carry status/error codes — mapped in ADR-5.
  Read/write must be **chunked** (~1 MiB); AFC errors are terminal for a connection —
  reopen on failure.
- **house_arrest**: send plist `{"Command": "VendContainer", "Identifier": "<bundleID>"}`
  over lockdown, then start AFC — the channel is rooted at the app's container.
  Apps without File Sharing reject the request → filter the app list by eligibility probe.
- **Pairing on macOS**: pair records live in the system and are exchanged **through
  usbmuxd** (`Pair`/`GetPairRecord`) — works unprivileged; no `/var/db/lockdown` access needed.
  Trust prompt appears on the iPhone screen on first connect.

---

## 7. UI specification (Finder-like)

```
┌────────────────────────────────────────────────────────────────────────┐
│ [Device ▾]  ◀ ▶   … / DCIM / 20241225        ▦ list grid   ⌕ filter   │  toolbar
├──────────────┬─────────────────────────────────────────────────────────┤
│ ▸ iPhone     │  Name ▲          Size        Kind         Date Modified │
│   ○ Photos   │  ┌────────────────────────────────────────────────┐    │
│   ○ Downloads│  │ IMG_4031.HEIC      3.4 MB   HEIC image   12-25 │    │
│   ○ Recordings│ │ IMG_4032.HEIC      2.9 MB   HEIC image   12-25 │    │
│   ○ Books    │  │ VID_0007.MOV       812 MB   QuickTime    12-25 │    │
│   ○ All Files│  │ ▸ 20241225          —        Folder       12-25 │    │
│ ▸ Apps  [P5] │  └────────────────────────────────────────────────┘    │
│              │                                                         │
├──────────────┴─────────────────────────────────────────────────────────┤
│ Kate's iPhone · iOS 26 · USB · 84.2 GB free of 128 GB   [copy 42% ▓▓░] │  status bar
└────────────────────────────────────────────────────────────────────────┘
```

- **Sidebar** (`NavigationSplitView`): device node → pinned Roots (Photos=/DCIM,
  Downloads, Recordings, Books, Podcasts) + "All Files" (root `/` browse); **Apps** section
  (Phase 5) listing File-Sharing apps. Only show pinned roots that exist on the device.
- **Content**: virtualized `List`/`Grid`, columns Name/Size/Kind/Modified, sortable, filter field.
- **Interactions**: single-click select, ⌘/⇧ multi-select, double-click folder→open or
  file→Quick Look, Space→Quick Look, Return→inline rename, ⌘O→export temp + open with
  default app, ⌘⌫→delete (confirm), ⌘⇧N→new folder, ⌘C/⌘V→copy/paste (Finder
  interoperable via `NSPasteboard` file URLs), Esc cancels rename/selection.
- **Context menus** per entry: Open, Quick Look, Rename, Duplicate (copy in place, "copy 2"),
  Move to…, Export…, Import… (folders), New Folder, Delete, Get Info.
- **Drag & drop both directions**: out = `NSFilePromiseProvider` (Finder receives real
  files as they stream); in = `onDrop` of file URLs; internal drag = move (with
  folder-into-own-subtree rejection).
- **No hidden state**: untrusted device, empty folder, iCloud-optimized photos absent,
  Wi-Fi device (slow link) each get explicit UI copy. Empty state says what to do.

---

## 8. Operation semantics (op → AFC calls → failure modes)

| UI op | Engine → Channel calls | Failure modes handled |
|-------|------------------------|-----------------------|
| Copy out | `read` (stream) → write temp file in dest → `rename` onto target | disk-full (pre-check + mid-stream), cancel, unplug, name collision → conflict policy |
| Copy in | read local (stream) → `writer` to `.<name>.isharepart` → `rename` to final | no space on device (`noSpaceLeft`), cancel (partial removed), collision |
| Move (same root) | `rename` only — atomic, instant | collision, cross-root (→ copy+delete composite) |
| Delete file | `remove` | `notFound` (already gone = success), permission |
| Delete folder | recursive walk: remove children depth-first, then folder | interrupted mid-way → report partially deleted; `directoryNotEmpty` retry loop |
| New folder | `makeDirectory` | `exists` → auto-suffix " folder 2" (Finder behavior) |
| Rename | `rename` | `exists`/case-only rename on case-insensitive volume, empty/`:`-containing names rejected |
| Batch ops | sequential queue, per-item status: done/failed/skipped | "Keep going / Stop" like Finder copy dialogs |

**Edge cases that MUST be covered by tests before each op ships** (acceptance list):

1. Unicode names: NFD/NFC mismatch Mac↔device, emoji, combining accents, CJK.
2. Names with `/`, `:`, leading/trailing spaces, only dots, 255-char names.
3. 5 000-entry folder: listing completes < 2 s, UI virtualized, no main-thread stalls.
4. 4 GB video copy: memory flat (streaming), cancel within 1 s, partial file cleaned up.
5. Mac disk full mid-copy-out: clear error, no partial file left at destination.
6. Device free space < source size: pre-check before starting.
7. Unplug mid-transfer: connection error surfaces, remaining batch marked failed, reconnect works.
8. Trust revoked mid-session: `.untrusted` state → re-pairing UI, channel reopened after.
9. Move folder into its own descendant: rejected before any I/O.
10. Rename to existing name / case-only flip: conflict dialog, not silent overwrite.
11. Dotfiles (`.DS_Store`-like entries) hidden but toggled visible.
12. Empty folders everywhere; missing pinned roots (device without Books).
13. Wi-Fi device: same ops work, progress shows slower throughput, no timeouts on long reads.

---

## 9. Testing & QA strategy

- **Unit tests** (`InMemoryChannel`, `InMemoryMonitor`): every op in §8, the 13 edge
  cases, conflict policies, progress math, cancellation semantics. One seam per test
  case, behavior not implementation (per `tdd` tests.md/mocking.md guidance).
- **Integration tests** (real device, opt-in: `ISHARE_INTEGRATION=1 ISHARE_UDID=<udid>`):
  connect → deviceInfo → create `/ishare_it_<ts>/` scratch dir → mkdir/write/read-back/
  rename/delete → scratch removed. Never touches `/DCIM` or user data. Requires device
  trusted + paired; skips cleanly when no device.
- **Manual QA** (`qa` skill at end of Phases 4 & 6): interactive session from the manual
  checklist below; findings filed as GitHub issues in the skill's user-perspective format.
  Checklist: trust flow cold/warm, USB + Wi-Fi, all 13 edge cases by hand on a real
  device, drag-out to Finder/Drag-out to Desktop, drag-in from Safari download, Quick
  Look on HEIC/MOV/PDF/txt, rename with Esc/Return/blur, copy 100 files batch + cancel,
  app-container browse for a File-Sharing app (e.g. VLC).
- **Performance budgets** (measured in integration runs): 10k-entry listing < 2 s to
  first paint; steady ≥ 25 MB/s USB copy; cancel latency ≤ 1 s; RSS growth ≤ 50 MB during
  a 4 GB copy.

---

## 10. Roadmap — tiny commits, each leaving the app working

Phases are sequential; within a phase, commits are vertical slices (red→green where tests apply).

### Phase 0 — Prerequisites & spike  (`prototype` skill) · ~2 days
| Commit | Content |
|--------|---------|
| 0.1 | Activate Xcode: `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` (user step — needs password). Connect iPhone with a USB **data** cable, unlock, accept Trust; verify `idevice_id -l` lists the UDID and `idevicepair validate` passes. Brew stack already installed; USB pairing also unlocks Wi-Fi attach (preflight needs the pair record — see §11) |
| 0.2 | `prototype/afc-probe` (throwaway, branch `spike/afc-probe`): CLI that lists devices, opens AFC, lists `/`, stats `/DCIM`, streams one file to /tmp, then mkdir→write→rename→delete in `/ishare_spike/` |
| 0.3 | Spike verdict committed (branch + note): unprivileged AFC confirmed on this Mac+phone; pin Vendor tags |

**Exit criteria:** probe reads a real photo's bytes and round-trips a file in a scratch dir
on the user's iPhone; trust dialog flow observed; answer to "which option" (B confirmed or
revised) recorded here.

### Phase 1 — `IDeviceCore` engine  (`tdd` + `domain-modeling` + `codebase-design`) · ~1–2 weeks
| Commit | Content |
|--------|---------|
| 1.1 | Package skeleton; `CONTEXT.md` glossary from §4 (domain-modeling) |
| 1.2 | `Entry`, `EntryInfo`, `DeviceFileError` + error mapping table vs pinned `afc.h` |
| 1.3 | `FileChannel` protocol + `InMemoryChannel` (semantics incl. error modes) — red→green |
| 1.4 | `Usbmux` wrapper: device add/remove events → `DeviceMonitor` seam — red→green w/ fake event pump |
| 1.5 | `Lockdown` wrapper: start AFC service; trust-state queries |
| 1.6 | `LibIMobileChannel`: list/info/mkdir/remove/rename over C API |
| 1.7 | `LibIMobileChannel`: chunked read/write streams; connection reopen-on-error |
| 1.8 | HouseArrest: VendContainer → app-rooted `FileChannel` |
| 1.9 | Integration test harness (`scripts/run-integration.sh`), first green device run |

**Exit criteria:** integration run green on real device; unit suite green with no device.

### Phase 2 — App shell, browse-only  · ~3 days
| Commit | Content |
|--------|---------|
| 2.1 | Xcode project, app target, `DeviceStore` on `@MainActor`, sidebar with device + pinned roots |
| 2.2 | File list (virtualized), breadcrumbs, status bar (name/iOS/link/free space) |
| 2.3 | Sorting, filter field, list/grid toggle; empty/loading/error states |

**Exit criteria:** browse real `/DCIM` with 1k+ entries, smooth scroll, live plug/unplug.

### Phase 3 — Operations  (`tdd`; kick off with `design-an-interface` on `TransferEngine`) · ~1 week
| Commit | Content |
|--------|---------|
| 3.1 | `TransferEngine` skeleton: queue, `TransferHandle` (progress/cancel), per-item states |
| 3.2 | Copy out/in with streaming, temp+rename atomicity, disk-space pre-check — edge cases 3–6 |
| 3.3 | Move (same-root rename; cross-root composite), delete recursive, new folder — edge cases 9, 8 |
| 3.4 | Conflict policies (ask/overwrite/keepBoth/skip) + batch "stop/keep going" UI — edge case 10 |
| 3.5 | Transfer popover UI: progress, MB/s, cancel, error list |

**Exit criteria:** all §8 ops + edge cases 3–10 pass unit tests; real-device round-trip green.

### Phase 4 — Finder-grade UX  · ~1 week
| Commit | Content |
|--------|---------|
| 4.1 | Context menus, multi-select semantics, inline rename (Return/Esc/blur) |
| 4.2 | Drag & drop: internal move + drag-in import — edge cases 1, 2, 9 |
| 4.3 | Drag-out via `NSFilePromiseProvider` (streaming promise fulfillment) |
| 4.4 | Quick Look panel (Space/double-click), ⌘O "open in app" via temp export |
| 4.5 | Pasteboard ⌘C/⌘V Finder interop; UndoManager for rename/move/create (delete = confirm, not undoable) |
| 4.6 | Dotfile toggle, `Get Info` popover, `qa` skill session #1 → issues filed |

**Exit criteria:** manual QA checklist passes on the user's iPhone; zero crashers in a day of dogfooding.

### Phase 5 — App containers (house_arrest) · ~2 days
| Commit | Content |
|--------|---------|
| 5.1 | Enumerate apps (installation_proxy), eligibility probe, sidebar **Apps** section |
| 5.2 | Browse/copy in app containers; same op surface as media root |

### Phase 6 — Packaging · ~2 days
| Commit | Content |
|--------|---------|
| 6.1 | `scripts/build-vendor.sh`: build 3 dylibs into `Contents/Frameworks`, `@rpath` verified with `otool` |
| 6.2 | Hardened runtime, Developer ID signing, notarization + stapling, DMG |
| 6.3 | Clean-machine run test (no brew, no Xcode) + `qa` session #2 |

### Phase 7 — Beyond MVP (each gated on MVP dogfooding)
Photos via `ImageCaptureCore` (library-grade, iCloud-aware downloads) · backup-based deep
access (messages/contacts/app data — parses `mobilebackup2` backups) · screenshots via
`screenshotr` · **Option C** pure-Swift stack experiment (usbmuxd+lockdown+AFC in Swift,
deleting all C deps) · app install/uninstall.

---

## 11. Environment findings (2026-12-22)

| Check | Result |
|-------|--------|
| macOS | 26.7.4 (25G429), arm64 |
| Xcode | ✅ activated — Xcode 27.3 (27C47), `xcode-select -p` → `/Applications/Xcode.app/Contents/Developer` |
| Homebrew | 7.0.22 |
| libplist/libusbmuxd/libimobiledevice | installed: 2.9.0 / 2.1.1_1 / 1.4.0_3 (dev builds); tools present incl. `afcclient`. Vendored release pins unchanged for the bundle |
| iPhone (Wi-Fi) | reachable via Bonjour `apple-mobdev2` when awake; attach was preflight-failing before USB pairing (`kAMDDeviceDisconnectedError`); **after USB pairing (✅ 18:44) Wi-Fi attach should succeed** — verify in Phase 2 device-event testing |
| iPhone (USB) | ✅ **resolved** — new **data** cable: kernel `enumerated 0x05ac/12a8 (iPhone) at 480 Mbps` (USB2), usbmuxd attached, `idevicepair validate` → **SUCCESS**. Original cable was charge-only (PD handshake ran, zero data transports — see progress log) |
| Phone identity | "Tmac Phone" · iPhone16,2 (16 Pro Max) · iOS 27.2 · 1 TB (≈286 GB free) · 21 entries under `/` |
| Repo | empty — greenfield |

### Phase 0 progress log

- **2026-12-22 18:2x** — Brew stack ✅ (libplist 2.9.0, libusbmuxd 2.1.1_1, libimobiledevice 1.4.0_3). Xcode ✅ activated (27.3). USB pairing ✗ pending: no USB enumeration; Wi-Fi attach still preflight-fails (device asleep at attempt time — ETIMEDOUT). Next: unlock phone while plugged (clears accessory approval), retry `idevice_id -l`; Wi-Fi fallback: phone awake + `idevice_id -n`.
- **2026-12-22 18:24** — Live replug capture (kernel log) verdict: **cable is charge-only**. USB-PD handshake ran (CC re-register, SOP/SOP′/SOP′′ attach, AppleUVDM), USB2/USB3 transports saw the connect but `USB3 active: NO`, **zero** xHCI/IOUSBHost enumeration events in the whole window, `ioreg -p IOUSB` still 0 devices, power path returned to off (`FetStatus=0`). Mac ports exonerated (historical connects, 0 enumeration failures). Fix: data-rated USB-C cable — the one shipped with the iPhone 16 Pro Max — direct to a Mac port, phone unlocked at plug-in; then Trust prompt → `idevice_id -l` → run the spike.
- **2026-12-22 18:44** — macOS 26.7.5 update; **data cable swapped → USB works**: enumeration @480 Mbps, usbmuxd attach, `idevicepair validate` SUCCESS (pair record pre-existed; earlier Wi-Fi preflight failures were device reachability, not trust).
- **2026-12-22 18:50** — `afcclient` round-trip green: devinfo, `ls /`, mkdir `/ishare_spike` → put → mv → info → get (**md5 identical** `9fac821f…`) → rm file → rm dir. Root matches §2 (DCIM, Downloads, Recordings, Books, Music, iTunes_Control, PhotoData, PublicStaging…).
- **2026-12-22 18:55** — **Swift spike green** (`prototype/afc-probe`, branch `spike/afc-probe`): minimal Swift binary drives usbmuxd → lockdown handshake → AFC; mkdir/write/rename/read-back/delete all pass, unprivileged. Pattern: `module.modulemap` over brew headers/dylibs. **ADR-2 confirmed. Phase 0 closed — start Phase 1.1 (package skeleton + `CONTEXT.md`).**
- **2026-12-22 19:3x** — **Phase 1 ✅ CLOSED.** `IDeviceCore` package: `Usbmux` (device list + event feed), `DeviceMonitor` seam (protocol, `DeviceEventDeduper`, `InMemoryMonitor`, `LibIMobileMonitor`), `Lockdown` (`IDevice`, `LockdownClient` actor, `LockdownProbe.trustState`, typed `LockdownError`), `FileChannel` seam (types, protocol, `InMemoryChannel`, `LibIMobileChannel` with chunked streams + reopen-on-error + house_arrest VendContainer roots). **27/27 tests green — 19 unit (InMemory semantics + deduper + monitor) + 8 real-device integration** (`scripts/run-integration.sh`). Device-verified surprises, folded into semantics: **AFC `MakeDir` is `mkdir -p`** (creates intermediates; fake updated); rename-to-missing-parent → `OBJECT_NOT_FOUND` 8 → `.notFound`; `VendContainer` for unknown bundle → `ApplicationLookupFailed` → `.appContainerRejected`. Divergences from plan: §10 commits 1.6–1.8 landed as one commit (single-file cohesion); `CStack` is a C target with `unsafeFlags` brew paths (systemLibrary cannot carry include flags) — Phase 6 vendoring replaces it; `yield(with:)` label + no `YieldResult` pattern-match inside actor code (toolchain quirk, documented in code); monitor continuations are id-keyed (fixes a supersession clobber-hang found by the tests themselves). Next: Phase 2.1 (app shell).

- **2026-12-22 19:4x** — **Phase 2.1–2.3 first cut ✅** — SwiftUI app shell as SwiftPM executable `iShareApp` (**divergence: no .xcodeproj yet** — headless-buildable here; migrate at Phase 6 packaging if signing requires it): NavigationSplitView, device sidebar + pinned roots (All Files / Photos / Downloads / Recordings / Books), read-only listing with folder drill-down, sort menu, status bar (device name · free/total · live state incl. untrusted), live plug/unplug via `LibIMobileMonitor`. Verified: clean build, launches, stays alive with device attached, 27/27 tests still green. Hand-assembled `/tmp/iShare.app` (Info.plist + ad-hoc codesign) opened for the user — **visual confirmation pending user** (screencapture blocked: no Screen Recording permission for this shell). Phase 6 replaces the bundle step with a real one + vendored dylibs.

- **2026-12-22 19:5x** — **Phase 4.0: search from current path ✅ (user-requested, inserted before Phase 3).** `FileChannel.search(from:query:options:)` — default implementation BFS-walks `list(_:)`, so every adapter (fake + real) gets search for free; breadth-first so shallow matches arrive first; results capped (500), cancellable, unreadable folders skipped. UI: `.searchable` toolbar field (Finder-style), 300 ms debounce, streaming results with per-row location subtitle, "n results / searching…" status, `No results` empty state; navigating clears the query. 6 unit tests + 2 device integration tests green; **full suite 35/35 with device attached**. Flake noted: one full-suite run showed 2 transient integration failures under multi-channel device contention (52 s run) — two consecutive full reruns green; Phase 3 will serialize integration device access. User feedback queued from dogfooding: sidebar folder-structure placement, status-bar/last-item layout, folder bookmarks, app icon (`clean-and-modern-app-1.jpg`).

- **2026-12-22 20:0x** — **Dogfooding round 2 ✅** (screenshot-verified): sidebar restructured per user — section header IS the device name; shortcut aliases (Photos/Downloads/Recordings/Books) merged under it; expandable structure rooted at `/` below (FolderTreeModel: lazy children, ancestors of current path auto-expanded, current folder highlighted); global "Folders" section removed (multi-device-ready layout — actual multi-device channels still Phase 3+); status bar confirmed inside the detail layout. Search field retained in toolbar. Suite 35/35.

- **2026-12-22 20:1x** — **Bookmarks ✅ (user-requested).** `BookmarkStore` (UserDefaults-persisted; renamed from Favorites to the user's term, per domain-modeling). Entry points: **Bookmarks menu** in the menu bar (Add Current Folder **⌘D**, saved-path list for one-click navigation, Clear All), toolbar bookmark button, sidebar "Bookmarks" section (right-click to remove), right-click "Add to Bookmarks" on any folder row and tree row. Glossary updated (Bookmark, Shortcut). Suite 35/35.

- **2026-12-22 20:1x** — **Dogfooding fix: reverted the raw device-folder tree** (user: "you put the device folders below the device. wrong. revert."). Correct design per user: the sidebar shortcuts (Photos/Downloads/Recordings/Books) ARE the tree — each is expandable in place (chevron lazy-loads that folder's subfolders, children recursively expandable), staying under its device for multi-device. FolderTreeModel slimmed to expansion state; the rooted-tree/reveal machinery removed as dead code. Single-line browse rows also restored (v1 look) — search results keep the two-line location layout.

- **2026-12-22 20:2x** — **Sidebar final form per user: "tree structures on the left: NO. only shortcuts."** Removed the expandable shortcut tree and FolderTreeModel entirely. Device section = plain shortcut rows (Photos/Downloads/Recordings/Books + All Files), Bookmarks section unchanged. Remote `github.com/macedot/ishare` added and pushed.

- **2026-12-22 20:2x** — **Remote added & pushed: `github.com/macedot/ishare`.** Gotcha: the GitHub repo was created with **SHA-256 object format**, our local repo was SHA-1 → push rejected with `mismatched algorithms`. Fixed by migrating local history via `git fast-export --all | git fast-import` into a fresh `git init --object-format=sha256` repo (preserves all commits/messages/authors/dates + the spike branch), rebasing onto the remote's initial commit (`-X ours` for the `.gitignore` add/add conflict, then appended `.DS_Store` to the GitHub Swift template). Local repo is now SHA-256 and tracks `origin/main`; `spike/afc-probe` pushed too. ⚠ Note: any other local clones of this project must be re-cloned (hash formats differ).

- **2026-12-22 20:3x** — **Phase 5 (Apps section) pulled forward ✅** — installation_proxy browse (full metadata — a restricted ReturnAttributes request omits the flag), filtered to `UIFileSharingEnabled` apps (25 on the test device), per-root browsing (BrowserModel carries Root; history entries carry root+path; DeviceStore caches one app-container channel). LANDrive paradox noted: its metadata declares File Sharing, but house_arrest lookup fails (`InstallationLookupFailed`) — likely offloaded/edge case; clicking it surfaces the typed "iOS blocks this app's folders" message. Suite 36/36 with device. All Files merged into the shortcuts group per user note.

- **2026-12-22 20:4x** — **LANDrive data FOUND and browsable ✅.** User-reported missing Music folder located at `Documents/LANdrive/Music/` inside the app container (artist library: Fleetwood Mac, Deep Purple, Daft Punk, Joe Satriani…; container also has `Downloads`, `The Stormlight Archive`, `TG-DVD`, `Music-Compilations`). Root cause of the earlier block: LANDrive's VendContainer lookup fails (`InstallationLookupFailed`) despite `UIFileSharingEnabled=true` — but **VendDocuments works and exposes exactly the Documents subtree** (device-verified: container root/Library/tmp denied, Documents readable). `LibIMobileChannel` now falls back VendContainer → VendDocuments per app, exposes `containerPath`, and the browser auto-lands in `/Documents` (loading spinner included). Regression test `testLANDriveContainerOpensViaDocumentsFallback` green on device. In-app path: **Apps → LAN drive → LANdrive → Music**; suggest bookmarking it with ⌘D.

- **2026-12-22 20:5x** — **Fix: coalesced concurrent app-channel opens.** Clicking an app fires three onChange-driven updates; each raced its own house_arrest connect and overlapping sessions for the same app can be rejected by the device — surfacing the wrong "blocked" error (user could not see LAN drive's Documents). DeviceStore now coalesces in-flight opens (all callers await one connect). Diagnostic test pins device behavior for parallel connects (green). Relaunch + retry LAN drive pending user confirmation.

- **2026-12-22 20:6x** — **Fix: visible "Documents" folder in fallback containers.** User review: the auto-redirect hid the very folder they were looking for. VendDocuments sessions deny listing the container root; the channel now returns a synthetic `Documents` root entry, so the navigation reads LAN drive → Documents → LANdrive → Music → #Games with every step a visible row. Removed the auto-redirect; per-app last-path memory kept for manual navigation. Integration test updated (root lists [Documents]; /Documents lists LANdrive) — green on device.

- **2026-12-22 20:7x** — **User confirmed inside LAN drive container** (screenshot: title "LAN drive", one visible row "Documents", status "1 items") — per-root browsing, fallback and loading feedback all working live. UX hardening: folder rows now carry an explicit ▸ open chevron (double-click on macOS List rows proved unreliable); row double-click kept alongside. Nav-bar attachment bug (toolbar defined but never attached) fixed earlier this round — title + ◀ ▶ ▲ 🔖 now visible.

- **2026-12-22 20:9x** — **MCP integration ✅** — the app now embeds a stateless MCP server (Streamable HTTP on `127.0.0.1:8613`, Network.framework, zero deps) exposing **16 tools that operate the live app state**: device_status, list_current, navigate/go_back/go_forward/go_up, search, list_apps/open_app, read_file/write_file, make_dir, delete, bookmarks, device_info_raw. Mounted into the agent toolset via `iShareMCPBridge` (stdio → HTTP proxy) as `mcp-ishare`. First MCP-driven operation immediately caught and fixed a real regression (navigate/goUp reset the active root to media — now root-preserving). Disable: `ISHARE_MCP=0`; port: `ISHARE_MCP_PORT`. Bound to loopback only; no device mutation without explicit tool calls.

- **2026-12-22 21:0x** — **Fix: reconnect-after-replug self-healing.** User replugged the device; the app stayed in `.failed("deviceDisconnected")` forever — the monitor-fired reconnect raced device readiness once and no retry existed. Now: `connect` retries 6× with backoff (untrusted short-circuits to the pairing screen), `lastUDID` survives disconnects, every `channel(for:)` call self-heals, and MCP `device_status` triggers reconnect. Verified: fresh app auto-connected via MCP status call.

- **2026-12-22 21:1x** — **Phase 3 early proof: first device→Mac transfer via the app's stack + MCP.** Navigated MCP-only to `LAN drive → Documents/LANdrive/Music/#Games/the_witcher_3_…`, read `01 The Trail.mp3` through `read_file` (base64), wrote byte-exact copy to `~/Downloads` (7,859,317 bytes declared = written, not truncated, `afinfo`-valid MP3). Real chunked binary transfer works; Phase 3 formalizes it with progress/conflicts/queue.

- **2026-12-22 22:0x** — **Wi-Fi support ✅ (ADR-6).** Device lookup was USB-only (`idevice_new` default); switched to `idevice_new_with_options(USBMUX | NETWORK)` — the app now attaches over Wi-Fi with the cable unplugged. Monitor already carried `connectionType`; the status bar shows a "Wi-Fi" badge. Multi-device collision surfaced and fixed: an iPad also broadcasting on the LAN flipped the connection — store now keeps a persisted **preferred device** (last successfully connected), skips non-preferred attach events, and falls back after 3s if the preferred device never appears. Integration suite passes 13/13 over Wi-Fi; recursive search costs ~87s (RTT multiplication, inherent to AFC-over-TCP) vs ~2s over USB — fine for browsing, throttled for deep searches.

- **2026-12-22 23:0x** — **Phase 3 ✅ (ADR-7).** `TransferEngine` (design-an-interface kickoff: 4 parallel designs, synthesized per ADR-7) — fire-and-forget ops (download/upload/copy/move/delete/rename/createFolder) over an internal serial queue actor; errors-as-values; temp+rename atomicity both sides; recursive folder walks; disk pre-checks (unknown device free space skips, mid-stream noSpaceLeft catches); conflict policies overwrite/keepBoth-suffix/skip/ask+stop; cancel cleans temp; disconnect fails the rest of the batch. UI: context menus (Download to…, Import…, Duplicate, Rename…, Delete…, New Folder…), status-bar progress+MB/s, transfers popover, conflict alert. MCP: `delete` now recursive; new `download_to_mac`, `rename`, `transfer_status`; server now preserves array/object arguments (scalar stringification caused "Invalid path"). 21 engine unit tests green (59 total). **Real device proof**: `02 Geralt of Rivia.mp3` (6,747,551 B) downloaded via MCP through the engine over Wi-Fi — size-exact, afinfo-valid, ≈277 KB/s Wi-Fi throughput; recursive delete + transfer_status verified. Phase 4 remains (Quick Look, drag&drop, multi-select, undo).

---

## 12. Risks & mitigations

| Risk | Likelihood | Mitigation |
|------|------------|------------|
| Sandboxed app can't reach `/var/run/usbmuxd` | certain if sandboxed | App Sandbox **off**; Developer ID distribution (ADR-1) |
| iOS/macOS update breaks lockdown handshake | low/medium | pinned vendored stack; upgrade = bump submodule tag; integration test gate |
| Trust dialog loops / revoked trust | medium | explicit TrustState UI, re-pair flow, edge case 8 test |
| LGPL static-link obligations | legal | bundle dylibs **dynamically** (ADR-2) |
| iCloud photos missing from /DCIM → "bug" reports | high | sidebar copy explains; Phase 7 ImageCaptureCore |
| Huge folders stall UI | medium | virtualized lists + async listing; budget in §9 |
| 4 GB copies blow memory | medium | strict chunked streaming; RSS budget in §9 |
| Wi-Fi device = very slow transfers | certain | show link type + throughput; recommend USB in status bar |
| Notarization blocked (dylib signing) | low | sign all dylibs in 6.1; test on clean machine |
| "iShare" name conflicts | low | naming decision deferred to Phase 6; not a code risk |
| Wi-Fi-only device: attach ignored without USB pair record; phone asleep drops off | **observed** (log evidence §11) | MVP pairs over USB once (Phase 0.1); Wi-Fi usable after pairing, USB recommended for bulk transfers (§2) |

---

## 13. Skills mapping (mattpocock, invoked per phase)

| Skill | When | Use |
|-------|------|-----|
| `prototype` | Phase 0 | the `afc-probe` spike answers "can we drive the device from Swift, unprivileged?" — throwaway branch, verdict folded into ADR-2 |
| `domain-modeling` | Phase 1 start, ongoing | create `CONTEXT.md` from §4; sharpen terms as they collide; ADRs here only if hard-to-reverse |
| `tdd` | Phases 1 & 3 | red→green at the **three pre-agreed seams** (ADR-4); vertical slices; no implementation-coupled tests |
| `codebase-design` | Phases 1 & 3 reviews | deep-module check on `FileChannel`/`TransferEngine` (deletion test, interface minimalism) |
| `design-an-interface` | Phase 3.1 kickoff | two parallel designs of `TransferEngine`, compared on depth/locality |
| `request-refactor-plan` | structural model | its Problem/Solution/Commits/Decisions/Testing/Out-of-scope shape informed this plan; commit slicing follows Fowler's "always working" rule |
| `qa` | Phases 4.6 & 6.3 | interactive QA against the manual checklist; issues filed user-perspective, no file paths |
| `grilling` | optional, before Phase 1 | stress-test this plan's assumptions (esp. Option B and seam choices) |
| `find-skills` | on demand | if a phase needs a capability no installed skill covers |
| `scaffold-exercises`, `migrate-to-shoehorn`, `git-guardrails-claude-code` | N/A | course/TS/hooks tooling — not applicable to this project |

---

## 14. Out of scope (MVP)

Backup/restore · messages/contacts/notes extraction · app install/uninstall ·
iCloud photo management · music playlist management · phone telephony features ·
Windows/Linux builds · jailbreak (AFC2) · App Store distribution · localization beyond English.

---

## 15. Open questions (non-blocking; resolved during build)

1. **Apple Developer Program membership?** — decides Developer ID + notarized DMG (§ADR-1)
   vs local-only signing. Personal use works either way.
2. Photos-first (DCIM-focused home screen) vs generic file browser first — current plan:
   generic browser with pinned roots; revisitable after Phase 2 dogfooding.
3. Delete-undo via local "trash staging" folder (copy-out before delete) — currently
   out (confirm dialog only); cheap follow-up if dogfooding shows fear of deletes.

**Next action:** Phase 0.1 — `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`, plug the iPhone via a USB data cable + Trust, confirm `idevice_id -l` lists it, then run the spike.
