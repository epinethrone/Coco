import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

enum NarrationDiag {
    private static let queue = DispatchQueue(label: "narration-diag-record")
}

#if DEBUG
extension NarrationDiag {
    private static var logURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("narration-diag.log")
    }

    static func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        queue.async {
            guard let logURL, let data = "\(stamp) \(line)\n".data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile(); handle.write(data); try? handle.close()
            } else {
                try? data.write(to: logURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                LocalDataHygiene.protectDiagnosticFile(logURL)
            }
        }
    }

    static var availability: String {
        #if canImport(FoundationModels)
        switch SystemLanguageModel.default.availability {
        case .available: return "available"
        case .unavailable(let reason): return "unavailable(\(reason))"
        }
        #else
        return "framework missing"
        #endif
    }

    /// `-NarrationSelfTest` at launch: asks the real model about made-up
    /// stretches of work, old style (tool phrases only) against new style
    /// (with the agent's own words), and logs each answer and its time.
    static func selfTest() async {
        log("selftest start availability=\(availability)")
        let cases: [(String, ActivityBrief)] = [
            ("old: shell only", ActivityBrief(goal: nil, steps: ["Running a command", "Running a command", "Running a script"], request: nil)),
            ("sessions", ActivityBrief(goal: nil, steps: ["Searching files", "Reading sessions.py", "Running a command"], request: nil,
                intent: "Let me check how the host handles session delete and archive routes")),
            ("running flag", ActivityBrief(goal: nil, steps: ["Reading HermesChat.swift", "Reviewing repository changes"], request: nil,
                intent: "The resume reply has a top-level running flag but the app only reads info.running")),
            ("tests", ActivityBrief(goal: nil, steps: ["Building the project", "Checking test results"], request: nil,
                intent: "Now running the full UI test suite on the simulator to make sure nothing regressed")),
            ("calendar", ActivityBrief(goal: nil, steps: ["Checking iCloud calendar"], request: "What is on tomorrow?",
                intent: "I will look at your calendar for tomorrow's meetings")),
            ("todo", ActivityBrief(goal: "Fix the sidebar delete animation", steps: ["Reading SidePanel.swift", "Editing SidePanel.swift"], request: nil)),
        ]
        let writer = OnDeviceActivityWriter()
        for (name, brief) in cases {
            let start = Date()
            let raw = await writer.write(brief)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let kept = ActivityText.accept(raw)
            log("selftest \(name): \(ms) ms raw=\(raw ?? "nil") kept=\(kept ?? "rejected")")
        }
        log("selftest end")
    }
}

/// Content-free timing for one turn: when the app sent it, when the first
/// host frame arrived, when the first words reached the transcript, when a
/// narration line was produced and when the turn ended. Only phase names,
/// per-phase durations and a total are recorded - never the prompt, the
/// reply, tool output or any other message text.
struct TurnLatency {
    enum Phase: String {
        case submitted      // the app handed the turn to the host
        case firstEvent     // the first host frame for this turn
        case firstVisible   // the first words reached the transcript
        case narration      // a narration line was produced for the turn
        case completed      // the turn ended
    }

    struct Event: Equatable {
        let phase: Phase
        let milliseconds: Int
    }

    private(set) var events: [Event] = []
    private var start = Date()
    private var last = Date()

    init() {
        start = Date()
        last = start
    }

    /// Records the time since the previous mark (or the start).
    mutating func mark(_ phase: Phase) {
        let now = Date()
        let milliseconds = Int(now.timeIntervalSince(last) * 1000)
        events.append(Event(phase: phase, milliseconds: milliseconds))
        last = now
    }

    /// Records once per phase, so a polled status line cannot skew the trace.
    mutating func markOnce(_ phase: Phase) {
        guard !events.contains(where: { $0.phase == phase }) else { return }
        mark(phase)
    }

    var totalMilliseconds: Int { Int(Date().timeIntervalSince(start) * 1000) }

    /// A single log line, built from phase names and numbers only. There is
    /// no field anywhere that could carry message text.
    var line: String {
        let phases = events.map { "\($0.phase.rawValue):\($0.milliseconds)ms" }.joined(separator: " ")
        return "turn-latency \(phases) total:\(totalMilliseconds)ms"
    }
}
#endif
