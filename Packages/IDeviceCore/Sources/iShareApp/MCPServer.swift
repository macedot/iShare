import Foundation
import Network
import FileChannel

/// One registered MCP tool. Handlers run on the MainActor and operate the
/// live app state (DeviceStore / BrowserModel / BookmarkStore). Arguments
/// arrive stringified (Sendable across the MainActor boundary).
struct MCPTool {
    let name: String
    let description: String
    let inputSchema: [String: Any]
    let handler: @MainActor ([String: Any]) async throws -> String
}

/// Minimal MCP (Model Context Protocol) server over Streamable HTTP, bound to
/// 127.0.0.1 only so automation agents can operate and test the running app.
/// Stateless: implements `initialize`, `tools/list`, `tools/call`, `ping`
/// over JSON-RPC 2.0. No sessions, no SSE — every POST gets one JSON reply.
@MainActor
final class MCPServer {
    private let port: UInt16
    private let tools: [MCPTool]
    private var listener: NWListener?

    init(port: UInt16 = 8613, tools: [MCPTool]) {
        self.port = port
        self.tools = tools
    }

    func start() {
        guard listener == nil else { return }
        do {
            let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.handle(connection) }
            }
            listener.stateUpdateHandler = { state in
                if case .failed(let error) = state {
                    print("[mcp] listener failed: \(error)")
                }
            }
            listener.start(queue: .main)
            print("[mcp] serving on http://127.0.0.1:\(port)/mcp")
        } catch {
            print("[mcp] could not listen on port \(port): \(error)")
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: .main)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) {
            [weak self] data, _, isComplete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }

            if let request = Self.parseHTTP(buffer) {
                if buffer.count >= request.headerEnd + request.contentLength {
                    let body = buffer.subdata(
                        in: request.headerEnd..<(request.headerEnd + request.contentLength))
                    let bodyString = String(decoding: body, as: UTF8.self)
                    Task { @MainActor in
                        let response = await self.dispatch(bodyString: bodyString,
                                                           method: request.method,
                                                           path: request.path)
                        self.send(response.payload,
                                  status: response.status,
                                  over: connection)
                    }
                    return
                }
                self.receive(connection, buffer: buffer) // need more body bytes
                return
            }
            if isComplete { connection.cancel(); return }
            self.receive(connection, buffer: buffer)
        }
    }

    // MARK: - HTTP

    private struct HTTPRequest {
        let method: String
        let path: String
        let headerEnd: Int
        let contentLength: Int
    }

    private static func parseHTTP(_ buffer: Data) -> HTTPRequest? {
        guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = buffer.subdata(in: 0..<separator.lowerBound)
        guard let header = String(data: headerData, encoding: .utf8) else { return nil }
        var lines = header.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var contentLength = 0
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2,
               parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                contentLength = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        return HTTPRequest(
            method: String(requestLine[0]),
            path: String(requestLine[1]),
            headerEnd: separator.upperBound,
            contentLength: contentLength)
    }

    private func send(_ payload: Data,
                      status: String = "200 OK",
                      contentType: String = "application/json",
                      over connection: NWConnection) {
        let head = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: \(contentType)\r\n"
            + "Content-Length: \(payload.count)\r\n"
            + "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(payload)
        connection.send(content: out,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: - JSON-RPC dispatch

    private func dispatch(bodyString: String, method: String, path: String)
    async -> (status: String, payload: Data) {
        if method != "POST" {
            return ("405 Method Not Allowed", Data("{}".utf8))
        }
        guard let message = try? JSONSerialization.jsonObject(
                  with: Data(bodyString.utf8)) as? [String: Any],
              let rpcMethod = message["method"] as? String else {
            return ("400 Bad Request",
                    Self.jsonRPCData(["jsonrpc": "2.0", "id": NSNull(),
                                      "error": ["code": -32700, "message": "Parse error"]]))
        }
        let id = message["id"] ?? NSNull()

        func result(_ result: Any) -> (status: String, payload: Data) {
            ("200 OK", Self.jsonRPCData(["jsonrpc": "2.0", "id": id, "result": result]))
        }
        func failure(_ code: Int, _ message: String) -> (status: String, payload: Data) {
            ("200 OK", Self.jsonRPCData(["jsonrpc": "2.0", "id": id,
                                         "error": ["code": code, "message": message]]))
        }

        switch rpcMethod {
        case "initialize":
            let params = message["params"] as? [String: Any]
            let version = (params?["protocolVersion"] as? String) ?? "2024-11-05"
            return result([
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "iShare", "version": "0.1.0"]
            ])
        case "notifications/initialized":
            return ("202 Accepted", Data())
        case "ping":
            return result([:])
        case "tools/list":
            let list = tools.map {
                ["name": $0.name, "description": $0.description, "inputSchema": $0.inputSchema]
            }
            return result(["tools": list])
        case "tools/call":
            let params = message["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            // Scalar arguments are stringified so they are Sendable across the
            // actor boundary; arrays/objects pass through for list-taking tools.
            // MainActor boundary; handlers parse typed values from strings.
            let rawArguments = params["arguments"] as? [String: Any] ?? [:]
            let arguments = rawArguments.mapValues { value -> Any in
                if value is [Any] || value is [String: Any] { return value }
                return String(describing: value)
            }
            guard let tool = tools.first(where: { $0.name == name }) else {
                return failure(-32602, "Unknown tool: \(name)")
            }
            do {
                let text = try await tool.handler(arguments)
                return result(["content": [["type": "text", "text": text]], "isError": false])
            } catch let deviceError as DeviceFileError {
                return result(["content": [["type": "text",
                                            "text": BrowserModel.describe(deviceError)]],
                               "isError": true])
            } catch {
                return result(["content": [["type": "text",
                                            "text": String(describing: error)]],
                               "isError": true])
            }
        default:
            return failure(-32601, "Method not found: \(rpcMethod)")
        }
    }

    private static func jsonRPCData(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}
