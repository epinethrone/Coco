#if DEBUG
import Foundation

/// Debug builds only. Records the shape of the host's sub-agent
/// events so the card can be checked against a real delegation.
/// It keeps only the fields the card needs: identity, counts,
/// status, timing and the tool's name. Prompts, summaries, tool
/// previews, reasoning and every other payload are reduced to a
/// length or dropped, and anything that looks like a credential,
/// an address or a home path is masked. The file stays in the
/// app's own Documents folder; nothing is sent anywhere.
enum DebugSubagentRecorder {
    static let fileName = "subagent-capture.jsonl"

    static var fileURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent(fileName)
    }

    private static let queue = DispatchQueue(label: "debug.subagent.recorder")

    private static let kept = [
        "task_count", "task_index", "subagent_id", "parent_id", "delegation_id", "depth",
        "model", "tool_count", "tool_name", "status", "duration_seconds", "api_calls",
    ]

    /// What would be written for one event, or nil when the event
    /// is not part of delegation.
    static func sanitized(_ event: [String: Any], at time: Date = Date()) -> [String: Any]? {
        guard let type = event["type"] as? String else { return nil }
        let payload = event["payload"] as? [String: Any] ?? [:]
        var row: [String: Any] = ["t": (time.timeIntervalSince1970 * 1000).rounded() / 1000, "type": type]
        if let seq = event["seq"] { row["seq"] = seq }

        if type.hasPrefix("subagent.") {
            for key in kept { if let value = payload[key] { row[key] = value } }
            if let goal = payload["goal"] as? String { row["goal"] = scrub(goal, limit: 80) }
            for key in ["summary", "text", "tool_preview"] {
                if let text = payload[key] as? String { row[key + "_len"] = text.count }
            }
            if payload["child_session_id"] is String { row["has_child_session"] = true }
            for key in ["files_read", "files_written", "toolsets"] {
                if let list = payload[key] as? [Any] { row[key + "_count"] = list.count }
            }
            return row
        }
        if (type == "tool.start" || type == "tool.complete"),
           (payload["name"] as? String) == "delegate_task" {
            row["tool_name"] = "delegate_task"
            if let id = payload["tool_id"] { row["tool_id"] = id }
            return row
        }
        if type == "message.start" { return row }
        if type == "message.complete" || type == "error" {
            if let status = payload["status"] as? String { row["status"] = status }
            return row
        }
        return nil
    }

    static func record(_ event: [String: Any]) {
        guard let row = sanitized(event), let url = fileURL,
              let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        queue.async {
            var line = data
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                LocalDataHygiene.protectDiagnosticFile(url)
            }
        }
    }

    /// Masks what must never reach a recording, then shortens.
    static func scrub(_ text: String, limit: Int) -> String {
        var out = text.replacingOccurrences(of: "\n", with: " ")
        let patterns = [
            "(?i)bearer\\s+\\S+",
            "(?i)\\b(sk|pk|ghp|gho|xox[a-z]|AKIA)[-_A-Za-z0-9]{8,}",
            "[A-Za-z0-9+/_=-]{28,}",
            "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}",
            "/Users/[^\\s]+",
            "(?i)(password|passwd|secret|token|api[_-]?key)\\s*[:=]\\s*\\S+",
        ]
        for pattern in patterns {
            out = out.replacingOccurrences(of: pattern, with: "[masked]", options: .regularExpression)
        }
        return out.count > limit ? String(out.prefix(limit)) + "…" : out
    }
}
#endif
