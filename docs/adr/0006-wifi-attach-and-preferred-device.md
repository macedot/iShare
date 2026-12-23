# Wi-Fi attach and a preferred device

iShare originally created device handles with the default lookup, which is USB-only — the app lost the device whenever the cable was unplugged. We now create handles with `IDEVICE_LOOKUP_USBMUX | IDEVICE_LOOKUP_NETWORK`, so usbmuxd's Wi-Fi (Bonjour) attach works identically to USB.

Once Wi-Fi is on, more than one device is normally visible (any iPhone/iPad on the LAN that was USB-trusted before). The app is single-active-device for now, so the store keeps a persisted **preferred device** (the last one that connected successfully): background attach events for other devices are ignored while connected, non-preferred devices are deferred (3 s fallback if the preferred one never shows), and the preferred UDID survives relaunches.

Consequences: browsing, search, and transfers work over Wi-Fi with no cable; recursive operations are latency-bound over Wi-Fi (each AFC `list()` is one RTT — a full-library search is tens of seconds vs ~2 s on USB), which is acceptable for browsing and throttled for deep searches. A true multi-device UI (pick/switch devices) is deferred to the multi-device phase; the preferred-device policy is the seam it will replace.
