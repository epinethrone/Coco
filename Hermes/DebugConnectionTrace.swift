#if DEBUG
import Foundation

/// Debug builds only. A one-line-per-call record of what the host answered
/// on the way from sign-in to a loaded conversation: the route or method,
/// the status or error code, and how many rows came back. No credentials,
/// cookies, tokens, request bodies or message text are written; a refusal
/// keeps the host's own short `detail` word. It lives in the app's own
/// Documents folder and goes nowhere.
enum DebugConnectionTrace {
    static let fileName = "host-trace.log"
    private static let queue = DispatchQueue(label: "debug.connection.trace")

    static var fileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent(fileName)
    }

    static func http(path: String, status: Int, data: Data?, error: Error? = nil) {
        var note = ""
        if let error { note = "error=\((error as NSError).domain)/\((error as NSError).code)" }
        else if let data, data.count <= 512 * 1024,
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let rows = object["sessions"] as? [Any] { note = "sessions=\(rows.count) total=\((object["total"] as? Int).map(String.init) ?? "-")" }
            else if let rows = object["messages"] as? [Any] { note = "messages=\(rows.count)" }
            // Refusal bodies may echo credentials, private paths or prompts.
            // Status codes and aggregate counts are sufficient diagnostics.
        }
        // Dynamic paths can contain private session or file identifiers.
        write("HTTP -> \(status) \(note)")
    }

    static func rpc(method: String, result: [String: Any]?, error: Error?) {
        if let error {
            let e = error as? HermesRPCError
            // Never retain an arbitrary remote error string, on any method.
            write("RPC \(method) -> error \(e?.code ?? 0)")
        } else {
            var note = ""
            if let rows = result?["messages"] as? [Any] { note += " messages=\(rows.count)" }
            if let rows = result?["sessions"] as? [Any] { note += " sessions=\(rows.count)" }
            write("RPC \(method) -> ok\(note)")
        }
    }

    private static func write(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        queue.async {
            guard let url = fileURL, let data = (stamp + " " + line + "\n").data(using: .utf8) else { return }
            // Bound diagnostic retention; replace pre-hardening logs on upgrade.
            let marker = UserDefaults.standard.bool(forKey: "redactedHostTraceV2")
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if !marker || size + data.count > 262_144 {
                try? FileManager.default.removeItem(at: url)
                UserDefaults.standard.set(true, forKey: "redactedHostTraceV2")
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data); try? handle.close()
            } else { try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
            var protectedURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? protectedURL.setResourceValues(values)
        }
    }
}
#endif
