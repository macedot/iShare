// Stdio MCP bridge: forwards newline-delimited JSON-RPC from stdin to the
// iShare app's HTTP MCP endpoint (http://127.0.0.1:8613/mcp by default) and
// prints each JSON response to stdout. Lets MCP clients that speak stdio
// operate the running iShare app.
import Foundation

let url = URL(string:
    ProcessInfo.processInfo.environment["ISHARE_MCP_URL"]
    ?? "http://127.0.0.1:8613/mcp")!

while let line = readLine() {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { continue }

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    request.httpBody = trimmed.data(using: .utf8)

    let semaphore = DispatchSemaphore(value: 0)
    let task = URLSession.shared.dataTask(with: request) { data, response, _ in
        if let http = response as? HTTPURLResponse,
           (200..<300).contains(http.statusCode),
           let data, !data.isEmpty,
           let body = String(data: data, encoding: .utf8) {
            print(body)
            fflush(stdout)
        }
        semaphore.signal()
    }
    task.resume()
    semaphore.wait()
}
