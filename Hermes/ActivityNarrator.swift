import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// What the avatar's status line may say about the purpose of a stretch of
/// work. Built only from sanitized, already-shortened phrases, never from raw
/// commands, file contents, credentials or message text.
struct ActivityBrief: Equatable {
    /// The agent's own in-progress task, when it keeps a todo list.
    var goal: String?
    /// Recent distinct operations as plain phrases ("Reading Chat.swift").
    var steps: [String]
    /// What the reader asked for, one sanitized line, for orientation only.
    var request: String?
    /// What the agent itself just said or thought it was about to do,
    /// shortened and sanitized: the clearest statement of purpose there is.
    var intent: String? = nil
    /// Asked again after a line came back too long for the header.
    var shorter = false
}

/// Writes one short line for a brief, or nil. The Apple on-device model is the
/// only writer; nothing leaves the phone.
protocol ActivityWriter: Sendable {
    func write(_ brief: ActivityBrief) async -> String?
}

enum ActivityText {
    /// Words that claim an outcome. A status line says what is going on, never
    /// that something worked.
    private static let outcomeWords: Set<String> = [
        "done", "completed", "complete", "finished", "fixed", "succeeded", "successfully", "success",
        "passed", "resolved", "ready", "solved", "created", "updated", "deleted", "saved", "sent",
    ]

    /// Strips what must never reach a model or a screen: addresses with
    /// queries, long opaque strings, secrets, emails, home paths. The limit
    /// is generous for the model's own brief; the status line is checked
    /// again against the pill's width.
    static func sanitize(_ raw: String?, limit: Int = 200) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        text = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let words = text.split(separator: " ").map { word -> String in
            let w = String(word)
            if w.contains("@") && w.contains(".") { return "" }
            if w.lowercased().hasPrefix("http") { return URLComponents(string: w)?.host ?? "" }
            if w.hasPrefix("/") || w.hasPrefix("~/") { return (w as NSString).lastPathComponent }
            if w.count >= 24, !w.contains(where: \.isWhitespace), w.rangeOfCharacter(from: .decimalDigits) != nil { return "" }
            return w
        }.filter { !$0.isEmpty }
        let joined = words.joined(separator: " ")
        guard !joined.isEmpty else { return nil }
        // Addresses, paths and opaque strings were reduced above; a line
        // that still carries a secret value is rejected whole, while words
        // like "token" or "password" on their own are only context.
        guard !SecretMasker.carriesSecret(joined) else { return nil }
        return String(joined.prefix(limit))
    }

    /// Host metadata is untrusted: reject command syntax, paths, identifiers
    /// and credential-shaped text instead of running a partial replacement
    /// on it. Used for anything the host puts on the status line or the
    /// model's brief.
    static func statusMetadata(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text.count <= 200, text.rangeOfCharacter(from: .newlines) == nil,
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\@`=(){}[];|<>")) == nil,
              !text.contains("_"), !text.split(whereSeparator: { $0.isWhitespace }).contains(where: { $0.hasPrefix("-") }),
              sanitize(text, limit: 200) == text else { return nil }
        return text
    }

    /// The model's reply, kept only if it reads as a present-tense status line
    /// that claims no outcome and fits the pill.
    static func accept(_ raw: String?, limit: Int = LiveStatus.limit) -> String? {
        guard var text = raw?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”.…"))) else { return nil }
        text = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        guard !text.isEmpty, text.count <= limit, statusMetadata(text) != nil else { return nil }
        let words = text.lowercased().split { !$0.isLetter }.map(String.init)
        guard let first = words.first, first.hasSuffix("ing"), first.count > 4 else { return nil }
        if words.contains(where: { outcomeWords.contains($0) }) { return nil }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// The last whole thought in a stretch of the agent's own words.
    static func intent(from raw: String) -> String? {
        let tail = String(raw.suffix(700))
        let parts = tail.components(separatedBy: CharacterSet(charactersIn: ".!?\n:")).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = parts.last(where: { $0.split(separator: " ").count >= 4 }) else { return nil }
        return sanitize(last, limit: 200)
    }

    /// The words that carry a thought, for telling a new purpose from a rewording.
    static func topic(_ text: String?) -> Set<String> {
        let stop: Set<String> = ["that", "this", "with", "from", "then", "there", "their", "about", "have", "into", "will",
                                 "need", "just", "also", "make", "sure", "check", "look", "what", "when", "where", "which"]
        return Set((text ?? "").lowercased().split { !$0.isLetter }.map(String.init).filter { $0.count > 3 && !stop.contains($0) })
    }

    static func overlap(_ a: Set<String>, _ b: Set<String>) -> Double {
        let union = a.union(b)
        return union.isEmpty ? 1 : Double(a.intersection(b).count) / Double(union.count)
    }

    private static let gerunds: [String: String] = [
        "fix": "Fixing", "add": "Adding", "build": "Building", "check": "Checking", "clean": "Cleaning up",
        "create": "Creating", "debug": "Debugging", "delete": "Removing", "draft": "Drafting", "find": "Finding",
        "implement": "Implementing", "investigate": "Investigating", "look": "Looking", "make": "Making",
        "move": "Moving", "plan": "Planning", "read": "Reading", "refactor": "Refactoring", "remove": "Removing",
        "rename": "Renaming", "research": "Researching", "review": "Reviewing", "run": "Running",
        "search": "Searching", "send": "Sending", "set": "Setting", "test": "Testing", "update": "Updating",
        "verify": "Verifying", "write": "Writing", "analyze": "Analyzing", "compare": "Comparing",
        "summarize": "Summarizing", "install": "Installing", "configure": "Configuring", "design": "Designing",
    ]

    /// Verbs and gerunds outside the table above, for the same question: a
    /// long request's preamble is only dropped when what follows is an
    /// action, not a noun.
    private static let extraVerbs: Set<String> = [
        "understanding", "considering", "evaluating", "examining", "inspecting", "exploring",
        "mapping", "tracing", "profiling", "measuring", "benchmarking", "migrating",
        "upgrading", "restoring", "organizing", "documenting", "annotating", "fixing",
        "reviewing", "checking", "comparing", "testing", "running", "reading", "writing",
        "updating", "editing", "searching", "counting", "waiting", "delegating", "using",
        "implementing", "investigating", "researching", "refactoring", "removing", "renaming",
        "creating", "building", "adding", "debugging", "verifying", "analyzing",
        "summarizing", "installing", "configuring", "designing",
    ]

    /// Whether a word is a known verb or gerund, used when trimming a
    /// preamble off a long request before it becomes a title.
    static func isVerbOrGerund(_ word: String) -> Bool {
        let lower = word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!"))
        if gerunds.keys.contains(lower) { return true }
        if gerunds.values.contains(where: { $0.lowercased() == lower }) { return true }
        return extraVerbs.contains(lower)
    }

    /// The base verb a leading gerund starts from, for imperative titles.
    static func baseVerb(_ gerund: String) -> String? {
        gerunds.first { $0.value.lowercased() == gerund.lowercased() }?.key
    }

    /// An in-progress todo as a status line: "Fix the sidebar" becomes
    /// "Fixing the sidebar". Nil when its first word is not a verb we know.
    static func line(fromTask raw: String?) -> String? {
        guard let text = sanitize(raw, limit: 120) else { return nil }
        let parts = text.split(separator: " ", maxSplits: 1).map(String.init)
        guard let head = parts.first else { return nil }
        let rest = parts.count > 1 ? " " + parts[1] : ""
        let key = head.lowercased()
        let line: String
        if let g = gerunds[key] { line = g + rest }
        else if key.hasSuffix("ing"), key.count > 4 { line = head + rest }
        else { return nil }
        let fitted = LiveStatus.shorten(line)
        return accept(fitted)
    }

    /// Only known public vocabulary crosses the inference boundary. Never
    /// send filenames, command arguments, addresses, or excerpts from chat.
    static func modelContext(_ raw: String?) -> String? {
        guard let text = statusMetadata(raw) else { return nil }
        let words = text.lowercased().split { !$0.isLetter }.map(String.init).filter(modelVocabulary.contains)
        guard words.count >= 2 else { return nil }
        return words.prefix(14).joined(separator: " ")
    }

    private static let modelVocabulary: Set<String> = [
        "the", "a", "an", "of", "to", "for", "in", "on", "and", "with", "system", "diagnostics", "settings",
        "memory", "architecture", "software", "version", "uptime", "network", "connection", "service",
        "data", "project", "files", "file", "documents", "document", "spreadsheet", "report", "reports", "logs", "log",
        "test", "tests", "results", "suite", "build", "code", "repository", "changes", "dependencies", "script", "command",
        "calendar", "events", "mail", "messages", "reminders", "contacts", "meetings", "notes", "photos", "image", "images",
        "search", "layout", "sidebar", "composer", "animation", "session", "sync", "history", "background", "performance",
        "storage", "disk", "account", "schedule", "device", "status", "permissions", "approval", "error", "errors",
        "review", "check", "read", "find", "investigate", "checking", "reviewing", "reading", "looking", "searching",
        "comparing", "investigating", "testing", "building", "running", "editing", "writing", "updating",
    ]
}

/// Decides when a stretch of work has changed purpose enough to ask the
/// writer again, keeps the answer tied to the conversation and turn it was
/// written for, and drops it the moment either changes.
@MainActor
final class ActivityNarrator {
    struct Result: Equatable { var text: String; var conversation: String; var turn: String; var signature: String }

    private(set) var current: Result?
    /// Called when a line arrives, so the status can be recomputed.
    var onChange: (() -> Void)?

    private let writer: ActivityWriter?
    private let minimumGap: TimeInterval
    private let settle: Duration
    private var conversation = ""
    private var turn = ""
    private var lastSignature = ""
    private var scheduledSignature = ""
    private var rejectedSignature = ""
    private var lastTopic: Set<String> = []
    private var lastAsked = Date.distantPast
    private var pending: Task<Void, Never>?
    private(set) var requests = 0

    /// The old default was eight seconds: a short operation could finish
    /// before a line existed. The deterministic line is immediate, and the
    /// writer is asked after two seconds so a long or ambiguous operation
    /// gets context without leaving the reader on a stale phrase.
    init(writer: ActivityWriter?, minimumGap: TimeInterval = 2, settle: Duration = .zero) {
        self.writer = writer; self.minimumGap = minimumGap; self.settle = settle
    }

    /// A new turn, or a different conversation: nothing carries over.
    func begin(conversation: String, turn: String) {
        if conversation == self.conversation, turn == self.turn { return }
        reset()
        self.conversation = conversation; self.turn = turn
    }

    func reset() {
        pending?.cancel(); pending = nil
        current = nil; lastSignature = ""; scheduledSignature = ""; rejectedSignature = ""
        lastTopic = []
        lastAsked = .distantPast
    }

    /// The text for this conversation and turn, or nil.
    func text(conversation: String, turn: String) -> String? {
        guard let current, current.conversation == conversation, current.turn == turn else { return nil }
        return current.text
    }

    /// Something happened. Asks the writer only when the purpose has changed:
    /// a new task, or enough new operations of a different shape, never per
    /// event, never more often than the gap.
    func note(_ brief: ActivityBrief, newOperation: Bool, now: Date = Date()) {
        guard writer != nil, !turn.isEmpty else { return }
        let signature = Self.signature(brief)
        let purposeChanged = signature != lastSignature
        let reworded = brief.goal == nil && brief.intent != nil && !lastTopic.isEmpty
            && ActivityText.overlap(ActivityText.topic(brief.intent), lastTopic) >= 0.5
        // The first operation asks at once, and so does a change of the
        // agent's own task or words. Work with no stated purpose never asks
        // again; the deterministic line names each step.
        let purposeful = brief.goal != nil || brief.intent != nil
        let asked = lastSignature.isEmpty
            || (purposeful && ((newOperation && purposeChanged && !reworded) || (brief.goal != nil && purposeChanged)))
        guard asked else { return }
        // One request per purpose: a burst of operations before the first
        // answer lands must not queue another one.
        guard scheduledSignature != signature else { return }
        if rejectedSignature == signature, now.timeIntervalSince(lastAsked) < minimumGap { return }
        schedule(brief, signature: signature)
    }

    /// Only length failed it, so a shorter ask can still succeed.
    static func tooLong(_ raw: String?) -> Bool {
        let line = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return line.count > LiveStatus.limit && ActivityText.accept(String(line.prefix(LiveStatus.limit))) != nil
    }

    static func signature(_ brief: ActivityBrief) -> String {
        if let goal = brief.goal { return "goal:" + goal.lowercased() }
        if let intent = brief.intent { return "intent:" + ActivityText.topic(intent).sorted().joined(separator: ",") }
        // Without the agent's own task or words, a stretch of tool work is
        // one purpose; the deterministic line names each step. This also
        // keeps a burst of operations from asking the model repeatedly
        // before the first answer has landed.
        return "ops"
    }

    private func schedule(_ brief: ActivityBrief, signature: String) {
        pending?.cancel()
        scheduledSignature = signature
        rejectedSignature = ""
        let conversation = conversation, turn = turn
        pending = Task { @MainActor [weak self] in
            guard let self, let writer = self.writer else { return }
            try? await Task.sleep(for: self.settle)
            guard !Task.isCancelled, conversation == self.conversation, turn == self.turn else { return }
            self.lastAsked = Date(); self.requests += 1
            #if DEBUG
            let began = Date()
            #endif
            var raw = await writer.write(brief)
            if raw != nil, ActivityText.accept(raw) == nil, Self.tooLong(raw) {
                var again = brief; again.shorter = true
                raw = await writer.write(again) ?? raw
            }
            #if DEBUG
            NarrationDiag.log("ask steps=\(brief.steps.count) intent=\(brief.intent?.count ?? 0)c goal=\(brief.goal != nil) request=\(brief.request != nil) -> \(Int(Date().timeIntervalSince(began) * 1000)) ms \(raw == nil ? "no answer" : "answer")")
            #endif
            // Stale: the reader moved on, or the turn ended, while it thought.
            guard !Task.isCancelled, conversation == self.conversation, turn == self.turn else { return }
            guard let text = ActivityText.accept(raw) else {
                #if DEBUG
                NarrationDiag.log("rejected (\(raw == nil ? "nothing" : "\(raw!.count)c, failed the line rules"))")
                #endif
                scheduledSignature = ""
                rejectedSignature = signature
                lastAsked = Date()
                return
            }
            #if DEBUG
            NarrationDiag.log("kept: \(text)")
            #endif
            self.lastSignature = signature; self.lastTopic = ActivityText.topic(brief.intent)
            self.current = Result(text: text, conversation: conversation, turn: turn, signature: signature)
            self.onChange?()
        }
    }
}

/// Apple's on-device model, when this phone has it ready.
struct OnDeviceActivityWriter: ActivityWriter {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }

    func write(_ brief: ActivityBrief) async -> String? {
        #if canImport(FoundationModels)
        guard Self.isAvailable else {
            #if DEBUG
            NarrationDiag.log("model \(NarrationDiag.availability)")
            #endif
            return nil
        }
        var lines: [String] = []
        if let request = ActivityText.modelContext(brief.request) { lines.append("Request topics: \(request)") }
        if brief.shorter { lines.append("Too long. Use at most 4 words.") }
        if let intent = ActivityText.modelContext(brief.intent) { lines.append("Current intent: \(intent)") }
        if let goal = ActivityText.modelContext(brief.goal) { lines.append("Current task: \(goal)") }
        let operations = brief.steps.suffix(6).compactMap(ActivityText.modelContext)
        if !operations.isEmpty { lines.append("Recent operations: " + operations.joined(separator: "; ")) }
        guard !lines.isEmpty else { return nil }
        let instructions = """
        You write the status line of an AI assistant that is working, for the person waiting. Reply with one \
        line of 3 to 6 words, present participle first, saying WHAT the assistant is trying to accomplish, for \
        example "Investigating session sync", "Checking iCloud events" or "Reviewing repository changes". \
        Base it on what the assistant just said it is doing, then on the current task; the recent operations are \
        only a hint. Never write about running commands, using tools or executing anything in general. Never say \
        anything finished, worked, passed or was fixed. No quotes, no punctuation at the end, no paths, no links.
        """
        let prompt = lines.joined(separator: "\n")
        return await NarrationDeadline.run(seconds: 5) {
            let session = LanguageModelSession(instructions: instructions)
            return try? await session.respond(to: prompt).content
        }
        #else
        return nil
        #endif
    }
}

/// Runs a model call with a deadline and returns at the deadline, or as soon
/// as the caller is cancelled, even when the call itself ignores
/// cancellation. A task group cannot do this: its scope waits for every child,
/// so a call that does not cooperate would hold the caller (and its narration
/// slot) long past the deadline. The abandoned call is cancelled and its
/// result discarded.
enum NarrationDeadline {
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String?, Never>?
        private var finished = false
        private var result: String?
        func install(_ value: CheckedContinuation<String?, Never>) {
            lock.lock()
            if finished { let held = result; lock.unlock(); value.resume(returning: held); return }
            continuation = value
            lock.unlock()
        }
        func finish(_ value: String?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            result = value
            let held = continuation
            continuation = nil
            lock.unlock()
            held?.resume(returning: value)
        }
    }

    static func run(seconds: Double, _ operation: @escaping @Sendable () async -> String?) async -> String? {
        let once = Once()
        let work = Task { once.finish(await operation()) }
        let timer = Task {
            try? await Task.sleep(for: .seconds(seconds))
            once.finish(nil)
        }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                once.install(continuation)
            }
        } onCancel: {
            once.finish(nil)
        }
        work.cancel()
        timer.cancel()
        return result
    }
}
