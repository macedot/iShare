// swift-tools-version: 6.0
import PackageDescription

// Dev-phase linking: brew-installed libimobiledevice stack (see docs/adr/0002).
// Phase 6 replaces this with in-tree vendored sources bundled into the app.
let brewInclude: [SwiftSetting] = [.unsafeFlags(["-Xcc", "-I/opt/homebrew/include"])]
let brewLibPath: [LinkerSetting] = [.unsafeFlags(["-L/opt/homebrew/lib"])]

let package = Package(
    name: "IDeviceCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "IDeviceCore", targets: ["Usbmux", "DeviceMonitor", "Lockdown", "FileChannel"]),
        .executable(name: "iShareApp", targets: ["iShareApp"])
    ],
    targets: [
        .target(
            name: "CStack",
            path: "Sources/CStack",
            cSettings: [.unsafeFlags(["-I/opt/homebrew/include"])],
            linkerSettings: [.unsafeFlags(["-L/opt/homebrew/lib"])]
        ),
        .target(name: "Usbmux", dependencies: ["CStack"], swiftSettings: brewInclude),
        .target(name: "DeviceMonitor", dependencies: ["Usbmux"], swiftSettings: brewInclude),
        .target(name: "Lockdown", dependencies: ["CStack"], swiftSettings: brewInclude),
        .target(
            name: "FileChannel",
            dependencies: ["Lockdown", "CStack"],
            swiftSettings: brewInclude
        ),
        .target(name: "TransferEngine", dependencies: ["FileChannel"], swiftSettings: brewInclude),
        .executableTarget(
            name: "iShareApp",
            dependencies: ["DeviceMonitor", "FileChannel", "Lockdown", "TransferEngine"],
            swiftSettings: brewInclude,
            linkerSettings: brewLibPath
        ),
        .executableTarget(
            name: "iShareMCPBridge",
            swiftSettings: brewInclude,
            linkerSettings: brewLibPath
        ),
        .testTarget(
            name: "IDeviceCoreTests",
            dependencies: ["DeviceMonitor", "FileChannel", "Lockdown", "TransferEngine"],
            swiftSettings: brewInclude,
            linkerSettings: brewLibPath
        )
    ],
    swiftLanguageModes: [.v6]
)
