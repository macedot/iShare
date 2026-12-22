# Vendored libimobiledevice device stack

iShare must talk to iPhones without jailbreak and with no runtime dependencies on the
user's machine. We vendor libplist/libusbmuxd/libimobiledevice (dev builds link
Homebrew copies; the release bundles the dylibs) rather than using Apple's private
`MobileDevice.framework` or a hand-rolled pure-Swift usbmuxd/lockdown/AFC stack.

Numbered ADR-2 in PLAN.md §3 (this is the first ADR filed in `docs/adr/`; numbering
follows PLAN to stay cross-referenceable).

## Considered Options

- **Pure Swift stack** — proven possible (spike + pymobiledevice3 precedent) but the
  pairing/TLS edge cases are the highest-risk code in the project; revisit as a Phase 7
  experiment once the app ships.
- **Private `MobileDevice.framework`** — undocumented, breaks across macOS versions,
  makes notarization/App-Store paths fragile. Rejected.
- **Homebrew dylibs at runtime** — breaks on clean machines. Dev-only.

## Consequences

- LGPL-2.1 → the app must ship the three dylibs **dynamically linked** (no static
  linking obligations).
- iOS-update churn is absorbed by upstream releases; upgrading = bumping the vendored
  submodule tag and re-running the gated device integration tests.
- Dev builds depend on `/opt/homebrew` paths via a module map; Phase 6 replaces this
  with in-tree vendored sources.
