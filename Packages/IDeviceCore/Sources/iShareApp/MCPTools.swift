import SwiftUI
import FileChannel
import Lockdown

/// Shared app-state controllers: owned by the App, consumed by views and by
/// the MCP server so automation operates the exact state the user sees.
@MainActor
final class AppControllers: ObservableObject {
    let store = DeviceStore()
    let browser = BrowserModel()
    let bookmarks = BookmarkStore()
    private var mcp: MCPServer?

    func start() {
        store.start()
        startMCP()
    }

    func startMCP() {
        guard mcp == nil else { return }
        let environment = ProcessInfo.processInfo.environment
        guard environment["ISHARE_MCP"] != "0" else { return }
        let port = UInt16(environment["ISHARE_MCP_PORT"] ?? "") ?? 8613
        mcp = MCPServer(port: port,
                        tools: MCPTools.build(store: store, browser: browser,
                                              bookmarks: bookmarks))
        mcp?.start()
    }
}

/// The MCP toolset: every tool operates the live app state — the same
/// DeviceStore/BrowserModel the UI renders — so agents test the real thing.
@MainActor
enum MCPTools {
    static func build(
        store: DeviceStore, browser: BrowserModel, bookmarks: BookmarkStore
    ) -> [MCPTool] {
        [
            MCPTool(
                name: "device_status",
                description: "Connection state, device name/UDID, storage, current root/path and entry count.",
                inputSchema: schema([:]),
                handler: { _ in
                    await store.ensureConnected()
                    return jsonString(statusSnapshot(store, browser))
                }
            ),
            MCPTool(
                name: "device_info_raw",
                description: "Raw AFC device info of the current root (model, total/free bytes, block size).",
                inputSchema: schema([:]),
                handler: { _ in
                    guard let channel = try await store.channel(for: browser.root) else {
                        throw DeviceFileError.deviceDisconnected
                    }
                    let info = try await channel.deviceInfo()
                    return jsonString([
                        "model": info.model ?? "",
                        "totalBytes": info.totalBytes ?? 0,
                        "freeBytes": info.freeBytes ?? 0,
                        "blockSize": info.blockSize ?? 0
                    ])
                }
            ),
            MCPTool(
                name: "list_current",
                description: "Entries of the folder currently shown in the app (name, kind, size, path).",
                inputSchema: schema([:]),
                handler: { _ in
                    entriesJSON(browser)
                }
            ),
            MCPTool(
                name: "navigate",
                description: "Navigate to a folder path. Optional root: \"media\" (device folders) or a File-Sharing app's bundle ID. Default: keep the current root.",
                inputSchema: schema(
                    ["path": ["type": "string", "description": "Absolute path, e.g. /DCIM or /Downloads"],
                     "root": ["type": "string", "description": "\"media\" or an app bundle ID (e.g. fr.webrox.landrive). Default: keep current."]],
                    required: ["path"]),
                handler: { args in
                    guard let path = args["path"] as? String else {
                        throw DeviceFileError.invalidArgument
                    }
                    let newRoot: Root
                    switch args["root"] {
                    case "media", "", nil: newRoot = browser.root
                    case let id?: newRoot = .app(bundleID: id)
                    }
                    browser.navigate(to: path, root: newRoot)
                    await browser.updateResults(using: store)
                    await waitForIdle(browser)
                    return entriesJSON(browser)
                }
            ),
            MCPTool(
                name: "go_back",
                description: "Back in navigation history.",
                inputSchema: schema([:]),
                handler: { _ in
                    browser.goBack()
                    await browser.updateResults(using: store)
                    await waitForIdle(browser)
                    return entriesJSON(browser)
                }
            ),
            MCPTool(
                name: "go_forward",
                description: "Forward in navigation history.",
                inputSchema: schema([:]),
                handler: { _ in
                    browser.goForward()
                    await browser.updateResults(using: store)
                    await waitForIdle(browser)
                    return entriesJSON(browser)
                }
            ),
            MCPTool(
                name: "go_up",
                description: "Up one folder level.",
                inputSchema: schema([:]),
                handler: { _ in
                    // Preserve the active root (media vs app container).
                    browser.goUp(root: browser.root)
                    await browser.updateResults(using: store)
                    await waitForIdle(browser)
                    return entriesJSON(browser)
                }
            ),
            MCPTool(
                name: "search",
                description: "Recursive search from the current path (empty query clears). Returns matches when done.",
                inputSchema: schema(
                    ["query": ["type": "string"]],
                    required: ["query"]),
                handler: { args in
                    browser.query = args["query"] as? String ?? ""
                    await browser.updateResults(using: store)
                    await waitForSearch(browser)
                    return entriesJSON(browser)
                }
            ),
            MCPTool(
                name: "clear_search",
                description: "Clear the active search and return to the plain listing.",
                inputSchema: schema([:]),
                handler: { _ in
                    browser.query = ""
                    await browser.updateResults(using: store)
                    await waitForIdle(browser)
                    return entriesJSON(browser)
                }
            ),
            MCPTool(
                name: "list_apps",
                description: "Installed File-Sharing apps (containers browsable via open_app).",
                inputSchema: schema([:]),
                handler: { _ in
                    let list = store.apps.map {
                        ["bundleID": $0.bundleID, "name": $0.name, "fileSharing": $0.fileSharing ?? false]
                    }
                    return jsonString(["count": list.count, "apps": list])
                }
            ),
            MCPTool(
                name: "open_app",
                description: "Open an app's container as the active root (restores its last visited path).",
                inputSchema: schema(
                    ["bundle_id": ["type": "string", "description": "Bundle identifier, e.g. fr.webrox.landrive"]],
                    required: ["bundle_id"]),
                handler: { args in
                    let bundleID = args["bundle_id"] as? String ?? ""
                    guard let app = store.apps.first(where: { $0.bundleID == bundleID }) else {
                        let available = store.apps.map(\.bundleID).joined(separator: ", ")
                        throw DeviceFileError.appContainerRejected(
                            "app not in list. Available: \(available)")
                    }
                    browser.openApp(app)
                    await browser.updateResults(using: store)
                    await waitForIdle(browser)
                    return entriesJSON(browser)
                }
            ),
            MCPTool(
                name: "read_file",
                description: "Read a device file from the current root; returns UTF-8 text or base64.",
                inputSchema: schema(
                    ["path": ["type": "string"],
                     "max_bytes": ["type": "integer", "description": "default 65536"]],
                    required: ["path"]),
                handler: { args in
                    guard let path = args["path"] as? String else {
                        throw DeviceFileError.invalidArgument
                    }
                    let maxBytes = Int(args["max_bytes"] ?? "") ?? 65_536
                    guard let channel = try await store.channel(for: browser.root) else {
                        throw DeviceFileError.deviceDisconnected
                    }
                    var data = Data()
                    var truncated = false
                    for try await chunk in await channel.read(path) {
                        data.append(chunk)
                        if data.count >= maxBytes { truncated = true; break }
                    }
                    var payload: [String: Any] = [
                        "path": path, "bytes": data.count, "truncated": truncated
                    ]
                    if let text = String(data: data, encoding: .utf8) {
                        payload["text"] = text
                    } else {
                        payload["base64"] = data.base64EncodedString()
                    }
                    return jsonString(payload)
                }
            ),
            MCPTool(
                name: "write_file",
                description: "Write (truncate-create) a UTF-8 text file in the current root. Replaces existing content.",
                inputSchema: schema(
                    ["path": ["type": "string"], "text": ["type": "string"]],
                    required: ["path", "text"]),
                handler: { args in
                    guard let path = args["path"] as? String,
                          let text = args["text"] as? String else {
                        throw DeviceFileError.invalidArgument
                    }
                    guard let channel = try await store.channel(for: browser.root) else {
                        throw DeviceFileError.deviceDisconnected
                    }
                    let data = Data(text.utf8)
                    try await channel.write(path, contents: chunkedStream(data))
                    return jsonString(["path": path, "bytes": data.count, "written": true])
                }
            ),
            MCPTool(
                name: "make_dir",
                description: "Create a directory (intermediate folders are created too, device-verified).",
                inputSchema: schema(
                    ["path": ["type": "string"]],
                    required: ["path"]),
                handler: { args in
                    guard let path = args["path"] as? String else {
                        throw DeviceFileError.invalidArgument
                    }
                    guard let channel = try await store.channel(for: browser.root) else {
                        throw DeviceFileError.deviceDisconnected
                    }
                    try await channel.makeDirectory(path)
                    return jsonString(["path": path, "created": true])
                }
            ),
            MCPTool(
                name: "delete",
                description: "Delete a file or EMPTY folder in the current root (recursion is not supported yet).",
                inputSchema: schema(
                    ["path": ["type": "string"]],
                    required: ["path"]),
                handler: { args in
                    guard let path = args["path"] as? String else {
                        throw DeviceFileError.invalidArgument
                    }
                    guard let channel = try await store.channel(for: browser.root) else {
                        throw DeviceFileError.deviceDisconnected
                    }
                    try await channel.remove(path)
                    return jsonString(["path": path, "deleted": true])
                }
            ),
            MCPTool(
                name: "bookmarks",
                description: "List bookmarks; with `path`, toggles that folder's bookmark.",
                inputSchema: schema(
                    ["path": ["type": "string", "description": "folder path to toggle"]]),
                handler: { args in
                    if let path = args["path"] as? String {
                        bookmarks.toggle(path)
                    }
                    return jsonString(["bookmarks": bookmarks.paths])
                }
            ),
        ]
    }

    // MARK: - Helpers

    private static func schema(_ properties: [String: Any], required: [String] = [])
    -> [String: Any] {
        var object: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { object["required"] = required }
        return object
    }

    private static func jsonString(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private static func rootLabel(_ root: Root) -> String {
        switch root {
        case .media: return "media"
        case .app(let bundleID): return "app:\(bundleID)"
        }
    }

    @MainActor
    private static func statusSnapshot(_ store: DeviceStore, _ browser: BrowserModel)
    -> [String: Any] {
        [
            "state": String(describing: store.state),
            "deviceName": store.deviceName ?? "",
            "udid": store.connectedUDID ?? "",
            "freeBytes": store.deviceInfo?.freeBytes ?? 0,
            "totalBytes": store.deviceInfo?.totalBytes ?? 0,
            "fileSharingApps": store.apps.count,
            "root": rootLabel(browser.root),
            "path": browser.path,
            "entries": browser.entries.count,
            "isLoading": browser.isLoading,
            "isSearching": browser.isSearching,
            "canGoBack": browser.canGoBack,
            "canGoForward": browser.canGoForward
        ]
    }

    @MainActor
    private static func entriesJSON(_ browser: BrowserModel) -> String {
        let entries: [[String: Any]] = browser.entries.map {
            [
                "name": $0.name,
                "kind": $0.kind == .directory ? "directory" : "file",
                "path": $0.path,
                "size": $0.size ?? -1,
                "modifiedAt": $0.modifiedAt?.timeIntervalSince1970 ?? 0
            ]
        }
        return jsonString([
            "root": rootLabel(browser.root),
            "path": browser.path,
            "count": entries.count,
            "entries": entries
        ])
    }

    @MainActor
    private static func waitForIdle(_ browser: BrowserModel, timeout: TimeInterval = 8) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !browser.isLoading { break }
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    @MainActor
    private static func waitForSearch(_ browser: BrowserModel, timeout: TimeInterval = 12) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !browser.isSearching { break }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    private static func chunkedStream(_ data: Data, chunkSize: Int = 256 * 1024)
    -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                continuation.yield(Data(data[offset..<end]))
                offset = end
            }
            continuation.finish()
        }
    }
}
