import Foundation

/// The words under the avatar while Hermes works. Everything here is read
/// from what the host already sent (its own tool labels and previews, the
/// call's arguments, its progress text); nothing asks a model to describe
/// the work. The rules follow Hermex's tool-call summary: a call is sorted
/// into a kind by its name, and the object comes from its arguments.
struct LiveTool: Equatable {
    var id: String
    var name: String
    var args: [String: String] = [:]
    /// The host's own short preview of the call's arguments.
    var context: String?
    /// The host's friendly label ("Gmail · Search"), when it made one.
    var hostLabel: String?
    /// A running MCP call's own progress message.
    var progress: String?
}

enum LiveStatus {
    enum Base: Equatable {
        case none, thinking, writing, compacting

        // The host sends the same kind for start and heartbeat. A heartbeat
        // does not change the presentation or restart the animation.
        mutating func applyCompactionStatus(_ payload: [String: Any]) -> Bool {
            let kind = payload["kind"] as? String
            if kind == "compacting" || kind == "compressing" {
                guard self != .compacting else { return false }
                self = .compacting
                return true
            }
            // The legacy manual route ends with a bare `_status_update("ready")`,
            // which the host serializes as {kind: "status", text: "ready"}.
            if kind == "compacted" || (kind == "status" && payload["text"] as? String == "ready") {
                guard self == .compacting else { return false }
                self = .thinking
                return true
            }
            return false
        }

        mutating func endCompaction() -> Bool {
            guard self == .compacting else { return false }
            self = .thinking
            return true
        }

    }

    static let collectingThoughts = "Collecting my thoughts…"
    static let paperOrbit = "coco-paper-orbit-loop-pages"

    static let limit = 34
    static let responding = "is responding"

    /// Objective vocabulary, not a quotation or abbreviation of a todo item.
    static func objective(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let tokens = Set(raw.lowercased().split { !$0.isLetter }.map(String.init))
        func has(_ words: String...) -> Bool { words.contains(where: tokens.contains) }
        if has("test", "tests", "coverage") { return "Reviewing tests" }
        if has("priority", "priorities", "assessment", "assess") { return "Assessing priorities" }
        if has("verify", "validate", "verification") { return "Verifying results" }
        if has("summary", "report", "summarize") { return "Preparing summary" }
        if has("activity") && has("redesign", "rebuild", "update") { return "Updating Activity" }
        if has("build", "compile", "compilation") { return "Preparing build" }
        if has("audit", "code", "source") { return "Reviewing code" }
        if has("inspect", "investigate", "review", "project", "structure") { return "Reviewing project" }
        if has("create", "prepare", "setup") && has("files", "file") { return "Preparing files" }
        if has("changes", "edit", "fix", "implement", "update") { return "Editing project" }
        return "Following plan"
    }

    /// Longer detail stays in Activity; an ellipsis is not an alternate description.
    static func compactOperation(_ label: String?) -> String? {
        guard let line = ActivityText.statusMetadata(label), line.count <= limit,
              !line.contains("…"), line.split(whereSeparator: \.isWhitespace).count <= 3,
              line.range(of: #"(?i)\b(?:phase|step)\s*\d"#, options: .regularExpression) == nil else { return nil }
        return ActivityText.accept(line)
    }

    static func compactTool(_ tool: LiveTool) -> String {
        if tool.name == "todo_list" { return "Recording todo list" }
        if tool.name == "tool_search" { return "Looking up tools" }
        if tool.name == "tool_describe" { return "Checking tool requirements" }
        if let specific = compactOperation(specificPhrase(for: tool)) { return specific }
        switch kind(of: tool.name) {
        case .shell: return "Running command"
        case .read: return "Reading file"
        case .write: return "Editing file"
        case .search: return "Searching files"
        case .web: return "Looking up information"
        case .list: return "Checking records"
        case .skill: return "Loading skill"
        case .memory: return "Saving context"
        case .delegate: return "Delegating work"
        case .bridge, .other: return "Using tool"
        }
    }

    /// The one line for the moment, or nil when nothing is going on.
    /// Order of importance: stopping, the running call, children, then the
    /// model's own thinking or writing. A specific operation always beats
    /// the task summary, so a short command is never described by a broad
    /// sentence that arrived earlier.
    static func line(tools: [LiveTool], subagents: Int, base: Base, stopping: Bool, turnActive: Bool,
                     summary: String? = nil, background: String? = nil) -> String? {
        if stopping { return "Stopping" }
        if base == .compacting { return collectingThoughts }
        if let newest = tools.last {
            let text = specificPhrase(for: newest) ?? fallbackPhrase(for: newest)
            let others = tools.count - 1
            guard others > 0 else { return text }
            let tail = " +\(others)"
            return fit(text, tail: tail)
        }
        if turnActive, base == .writing { return responding }
        if subagents > 0 { return subagents == 1 ? "1 subagent working" : "\(subagents) subagents working" }
        // Confirmed background work keeps the line once the turn is over; while
        // the model itself is working, the line describes that instead.
        if !turnActive, let background { return background }
        guard turnActive else { return nil }
        return summary ?? "Thinking"
    }

    // MARK: One tool

    enum Kind { case shell, read, write, search, web, list, skill, memory, delegate, bridge, other }

    static func kind(of rawName: String) -> Kind {
        let name = normalized(rawName)
        if name == "tool_call" || name == "tool_search" || name == "tool_describe" { return .bridge }
        if name == "subagent_progress" || name == "delegate_task" { return .delegate }
        if name.contains("skill") { return .skill }
        if name.contains("memory") { return .memory }
        if name.contains("terminal") || name.contains("shell") || name.contains("command")
            || name.contains("process") || name == "execute_code" { return .shell }
        if name.contains("read") || name.contains("view") || name.contains("open") || name == "vision_analyze" { return .read }
        if name.contains("list") || name == "todo" { return .list }
        if name.contains("web") || name.contains("fetch") || name.contains("curl")
            || name.contains("extract") || name.contains("browse") || name.contains("navigate") { return .web }
        if name.contains("search") || name.contains("grep") || name.contains("find") { return .search }
        if name.contains("write") || name.contains("patch") || name.contains("edit") || name.contains("create") || name.contains("send") { return .write }
        return .other
    }

    static func phrase(for tool: LiveTool) -> String {
        specificPhrase(for: tool) ?? fallbackPhrase(for: tool)
    }

    /// An actual description of the current operation beats a broad task
    /// summary and a mechanical host label ("Terminal · Run" says nothing).
    static func specificPhrase(for tool: LiveTool) -> String? {
        if let progress = ActivityText.statusMetadata(tool.progress) { return shorten(progress) }
        let kind = kind(of: tool.name)
        if let label = ActivityText.statusMetadata(tool.hostLabel) {
            let words = label.lowercased().split { !$0.isLetter }.map(String.init)
            let generic: Set<String> = ["terminal", "shell", "run", "running", "working", "command", "commands", "tool", "execute", "executing"]
            if !words.isEmpty, !words.allSatisfy(generic.contains) { return shorten(naturalLabel(label)) }
        }
        if let natural = connectedAppPhrase(tool) { return natural }
        if kind == .shell {
            let line = shellPhrase(tool.args["command"] ?? tool.context)
            return ["Running a command", "Running a script", "Running a project task"].contains(line) ? nil : line
        }
        if [.read, .write, .search, .web, .list, .skill].contains(kind) {
            return fallbackPhrase(for: tool)
        }
        return nil
    }

    private static func fallbackPhrase(for tool: LiveTool) -> String {
        let kind = kind(of: tool.name)
        // A command's text is never read out; it stays in the step's detail.
        if kind == .shell { return shellPhrase(tool.args["command"] ?? tool.context) }
        let object = object(of: tool, kind: kind)
        switch kind {
        case .read: return join("Reading", object)
        case .write: return join("Editing", object)
        case .search: return join("Searching", object)
        case .web: return join("Looking up", object)
        case .list: return join("Looking through", object)
        case .skill: return join("Loading skill", object)
        case .memory: return "Saving to memory"
        case .delegate: return "Delegating"
        case .bridge: return join("Using", object) == "Using" ? "Using a connected app" : join("Using", object)
        case .shell: return "Running a command"
        case .other:
            let pretty = prettyName(tool.name)
            return pretty.isEmpty ? "Working" : fit("Using " + pretty, tail: "")
        }
    }

    // MARK: Connected apps

    private static let providers: [String: String] = [
        "icloud": "iCloud", "whatsapp": "WhatsApp", "outlook": "Outlook", "gmail": "Gmail",
        "google": "Google", "github": "GitHub", "notion": "Notion", "slack": "Slack",
        "homeassistant": "Home Assistant", "xcode": "Xcode", "blender": "Blender",
    ]
    private static let nouns: [(key: String, words: String)] = [
        ("calendar", "calendar"), ("event", "calendar"), ("reminder", "reminders"), ("mail", "mail"),
        ("message", "messages"), ("chat", "chats"), ("contact", "contacts"), ("note", "notes"),
        ("drive", "files"), ("file", "files"), ("health", "health data"), ("birthday", "birthdays"),
        ("map", "maps"), ("place", "places"), ("issue", "issues"), ("repo", "repositories"),
        ("page", "pages"), ("light", "lights"), ("media", "media"),
    ]

    /// The verb of an action word as a present-tense phrase start.
    private static func verbPhrase(_ action: String) -> String? {
        switch action {
        case "list", "get", "read", "check", "show", "view", "fetch", "describe", "inspect", "status", "info": return "Checking"
        case "search", "find", "lookup", "query": return "Searching"
        case "create", "add", "new", "write", "save": return "Creating"
        case "update", "edit", "set", "move", "rename", "complete", "patch": return "Updating"
        case "send", "reply", "post", "broadcast": return "Sending"
        case "delete", "remove", "clear", "archive": return "Removing"
        case "download": return "Downloading"
        default: return nil
        }
    }

    /// "Checking iCloud calendar" from `mcp__icloud_cal__calendar_list_events`,
    /// or from the bridge's `name` argument. Nil when the operation is not
    /// one of those it can be read from: the caller then keeps what it has.
    static func connectedAppPhrase(_ tool: LiveTool) -> String? {
        var raw = tool.name
        if kind(of: raw) == .bridge {
            guard let inner = tool.args["name"] ?? tool.args["tool"], !inner.isEmpty else { return nil }
            raw = inner
        }
        guard raw.lowercased().hasPrefix("mcp__") else { return nil }
        let parts = raw.components(separatedBy: "__").filter { !$0.isEmpty }
        guard parts.count >= 3 else { return nil }
        let server = parts[1].lowercased()
        let words = parts.dropFirst(2).joined(separator: "_").lowercased().split(separator: "_").map(String.init)
        guard let action = words.first(where: { verbPhrase($0) != nil }), let verb = verbPhrase(action) else { return nil }
        let provider = server.split(separator: "_").compactMap { providers[String($0)] }.first
        let noun = words.compactMap { w in nouns.first { w.hasPrefix($0.key) }?.words }.first
        guard provider != nil || noun != nil else { return nil }
        let object = [provider, noun].compactMap { $0 }.joined(separator: " ")
        return fit(verb + " " + object, tail: "")
    }

    /// A host label of the mechanical "list · iCloud" or "list • iCloud" shape,
    /// said as a phrase. Anything else is left alone.
    static func naturalLabel(_ label: String) -> String {
        let separators = [" · ", " • ", " | "]
        for sep in separators where label.contains(sep) {
            let pieces = label.components(separatedBy: sep).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pieces.count == 2 else { continue }
            if let verb = verbPhrase(pieces[0].lowercased()) { return verb + " " + pieces[1] }
            if let verb = verbPhrase(pieces[1].lowercased()) { return verb + " " + pieces[0] }
        }
        return label
    }

    /// Recognize simple diagnostics without echoing any argument. Compound
    /// calls remain one operation; don't treat text inside shell quotes as
    /// commands.
    private static func systemCheckPhrase(_ command: String) -> String? {
        guard command.count <= 4_000,
              command.rangeOfCharacter(from: CharacterSet(charactersIn: "'\"`$\\\"(){}<>")) == nil else { return nil }
        let pieces = command.split { ";&|\n".contains($0) }
        let phrases: [String] = pieces.compactMap { part in
            var words = part.split(whereSeparator: \.isWhitespace).map(String.init)
            while let first = words.first, ["env", "sudo", "time", "command"].contains(first) || first.contains("=") {
                words.removeFirst()
            }
            guard let first = words.first?.split(separator: "/").last else { return nil }
            let args = words.dropFirst()
            switch first {
            case "uname", "arch":
                if first == "arch" || args.contains("-m") || args.contains("--machine") { return "Checking system architecture" }
                return "Checking system details"
            case "uptime": return "Checking uptime"
            case "sw_vers", "lsb_release", "hostnamectl": return "Checking software version"
            case "vm_stat", "free", "memory_pressure": return "Checking memory"
            case "sysctl" where args.contains("kern.boottime"): return "Checking uptime"
            case "sysctl" where args.contains("hw.memsize") || args.contains("hw.physmem"): return "Checking memory"
            case "sysctl" where args.contains("hw.machine"): return "Checking system architecture"
            case "df": return "Checking disk space"
            case "cat" where args.contains("/etc/os-release"): return "Checking software version"
            case "cat" where args.contains("/proc/meminfo"): return "Checking memory"
            case "cat" where args.contains("/proc/uptime"): return "Checking uptime"
            default: return nil
            }
        }
        guard !phrases.isEmpty, phrases.count == pieces.count else { return nil }
        return Set(phrases).count > 1 ? "Checking system details" : phrases.first
    }

    /// What a command is for, from the program and its verb alone. The
    /// command's own text (paths, URLs, secrets) is never shown.
    static func shellPhrase(_ command: String?) -> String {
        guard let command, !command.isEmpty else { return "Running a command" }
        let simple = command.trimmingCharacters(in: .whitespacesAndNewlines)
        // A literal echo after sleep is only a completion marker; a
        // compound command with another operation is not just a wait.
        let waitPattern = #"^sleep\s+([1-9][0-9]{0,3})(?:\s*&&\s*echo\s+[^$`;&|<>\\\n]+)?$"#
        if let match = simple.range(of: waitPattern, options: .regularExpression), match == simple.startIndex..<simple.endIndex,
           let duration = simple.split(whereSeparator: { $0.isWhitespace || $0 == "&" }).dropFirst().first,
           let seconds = Int(duration), (1...3600).contains(seconds) {
            return "Waiting \(seconds) \(seconds == 1 ? "second" : "seconds")"
        }
        if simple == "false" { return "Running exit check" }
        // Recognize an explicit source-file count, never echo its arguments.
        if simple.range(of: #"^\s*(?:find|fd)\s+[^|;&\n]*[\x22']?\*\.swift[\x22']?\s*\|\s*wc\s+-l\s*$"#,
                        options: .regularExpression) != nil { return "Counting Swift files" }
        if let systemCheck = systemCheckPhrase(command) { return systemCheck }
        // Several commands chained: the last real one is what is happening.
        let parts = command.components(separatedBy: CharacterSet(charactersIn: ";&|\n")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let skip: Set<String> = ["sudo", "env", "time", "nohup", "cd", "export", "source", "set", "echo", "true"]
        func words(_ part: String) -> [String] {
            part.split(separator: " ").map { String($0).lowercased() }
                .filter { !$0.contains("=") }
                .map { $0.split(separator: "/").last.map(String.init) ?? $0 }
        }
        let partWords = parts.map(words)
        guard let chosen = partWords.indices.reversed().first(where: { idx in
                  partWords[idx].first.map { !skip.contains($0) } ?? false }),
              let program = partWords[chosen].first else { return "Running a command" }
        let words = partWords[chosen]
        // A pipeline that ends in a counter is a counting operation; what
        // it counts comes from the segment feeding it.
        if program == "wc" {
            let producer = (0..<chosen).reversed().lazy
                .compactMap { partWords[$0].first }
                .first { !skip.contains($0) }
            switch producer {
            case "find", "fd", "ls": return "Counting files"
            case "grep", "rg", "ag", "ack": return "Counting matches"
            default: return "Counting lines"
            }
        }
        let rest = Set(words.dropFirst())
        func has(_ any: String...) -> Bool { any.contains { rest.contains($0) } }
        switch program {
        case "pytest", "jest", "vitest", "rspec", "phpunit": return "Checking test results"
        case "git", "gh": return has("push", "pull", "fetch", "clone") ? "Syncing the repository" : "Reviewing repository changes"
        case "xcodebuild":
            return has("test", "test-without-building", "build-for-testing") ? "Checking test results" : "Building the project"
        case "swift", "cargo", "go", "npm", "pnpm", "yarn", "make", "gradle", "mvn", "python", "python3", "uv":
            if has("test", "pytest", "unittest") { return "Checking test results" }
            if has("build", "compile", "check") { return "Building the project" }
            if has("install", "add", "sync") { return "Installing dependencies" }
            return program.hasPrefix("python") ? "Running a script" : "Running a project task"
        case "pip", "pip3", "brew", "apt", "apt-get", "gem", "bundle": return "Installing dependencies"
        case "curl", "wget", "http": return "Fetching data from the web"
        case "grep", "rg", "ag", "find", "fd", "ack": return "Searching the project"
        case "ls", "cat", "head", "tail", "sed", "awk", "tree", "stat", "less", "file": return "Looking through files"
        case "sleep", "wait": return "Waiting"
        case "ssh", "scp", "rsync": return "Working on another machine"
        case "docker", "systemctl", "launchctl", "journalctl", "kubectl", "service": return "Checking a service"
        case "node", "ruby", "bash", "sh", "zsh": return "Running a script"
        default: return "Running a command"
        }
    }

    private static func object(of tool: LiveTool, kind: Kind) -> String? {
        let a = tool.args
        func first(_ keys: [String]) -> String? { keys.compactMap { clean(a[$0]) }.first }
        var found: String?
        switch kind {
        case .read, .write, .list:
            found = first(["path", "file_path", "file", "dir"]).map { ($0 as NSString).lastPathComponent }
        case .search:
            found = first(["query", "pattern", "q", "text", "subject"])
        case .web:
            if let url = first(["url", "uri"]) { found = URLComponents(string: url)?.host ?? url }
            else { found = first(["query", "q"]) }
        case .skill:
            found = first(["name", "skill"])
        case .bridge:
            found = first(["name", "tool", "query"]).map(prettyName)
        default: break
        }
        return found ?? clean(tool.context).map { oneLine($0) }
    }

    // MARK: Words

    static func prettyName(_ raw: String) -> String {
        var name = raw
        if name.hasPrefix("mcp__") {
            let parts = name.split(separator: "_", omittingEmptySubsequences: true).map(String.init)
            // mcp__server__tool_name: the last double-underscore segment is the tool.
            let segs = name.components(separatedBy: "__").filter { !$0.isEmpty }
            name = segs.count > 2 ? segs.dropFirst(2).joined(separator: " ") : (parts.last ?? name)
        } else if name.hasPrefix("mcp.") {
            name = name.split(separator: ".").dropFirst().joined(separator: " ")
        }
        let words = name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return words.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func normalized(_ raw: String) -> String {
        var n = raw.lowercased()
        if let r = n.range(of: "mcp__") { n = String(n[r.upperBound...]) }
        return n
    }

    private static func clean(_ text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return oneLine(t)
    }

    private static func oneLine(_ t: String) -> String {
        t.split(whereSeparator: \.isNewline).first.map(String.init) ?? t
    }

    private static func join(_ verb: String, _ object: String?) -> String {
        guard let object, !object.isEmpty else { return verb }
        return fit(verb + " " + object, tail: "", fallback: verb)
    }

    /// Cuts at a word, with an ellipsis; never mid-word, never over the limit.
    static func shorten(_ text: String, to max: Int = limit) -> String {
        guard text.count > max else { return text }
        let cut = text.prefix(max - 1)
        let words = cut.split(separator: " ", omittingEmptySubsequences: false)
        let base = words.count > 1 ? words.dropLast().joined(separator: " ") : String(cut)
        return base.trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func fit(_ text: String, tail: String, fallback: String? = nil) -> String {
        if text.count + tail.count <= limit { return text + tail }
        if let fallback, fallback.count + tail.count <= limit, text.count > limit { return shorten(text, to: limit - tail.count) + tail }
        return shorten(text, to: limit - tail.count) + tail
    }
}

// MARK: - The pill line
//
// One function turns the operation that is running into the line under the
// avatar. The live path, the line rebuilt on returning to a chat (or on
// attaching to a run another client started) and the replay rig all reach
// it through HermesChat.currentStatusLine, so the three cannot drift.
// The older helpers above (`line`, `phrase`, `compactTool`, `objective`) are
// kept because tests pin their wording; the chat pill no longer calls them
// for a running operation.

extension LiveStatus {
    /// Characters the pill may use. StatusGlass caps the status text at
    /// 246 pt: the reference design's 274 pt bubble (layout width - 2 x 56 - 16 on a 402 pt
    /// screen) less Coco's 2 x 14 pt padding. SF at the 12 pt caption size
    /// averages about 6 pt per character, so 38 characters stay inside it
    /// with room for wide letters; a longer object is cut at a word instead.
    static let pillLimit = 38

    /// What the pill says about one operation. `specific` is true when the
    /// words come from evidence about this very call (its file, query,
    /// program, connector); false for a fallback that only names the kind of
    /// tool, which a better source (the agent's phase, the on-device
    /// narration) may replace.
    struct PillOperation: Equatable {
        var text: String
        var specific: Bool
    }

    /// The agent's own bookkeeping: naming its work is not work.
    static func isHiddenToolName(_ raw: String?) -> Bool {
        guard let name = raw?.lowercased(), !name.isEmpty else { return false }
        let hidden = "declare_work_intent"
        return name == hidden || name.hasSuffix(":" + hidden) || name.hasSuffix("__" + hidden) || name.hasSuffix("." + hidden)
    }

    /// Hidden directly, or wrapped in the v1.1.1 `tool_call` bridge.
    static func isHiddenTool(_ tool: LiveTool) -> Bool {
        if isHiddenToolName(tool.name) { return true }
        return isBridgeCall(tool.name) && isHiddenToolName(tool.args["name"] ?? tool.args["tool"])
    }

    static func isBridgeCall(_ raw: String) -> Bool {
        let name = raw.lowercased()
        return name == "tool_call" || name.hasSuffix(":tool_call")
    }

    /// The one shared function: the running operation as a short line that
    /// names its object. Nil for a hidden tool. Never a command, a path, a
    /// secret or an "app · action" label.
    static func pillOperation(for tool: LiveTool) -> PillOperation? {
        guard !isHiddenTool(tool) else { return nil }
        // The tool's own progress words, when it reports any, are the most
        // current account of the call.
        if let progress = pillWords(tool.progress) { return PillOperation(text: progress, specific: true) }
        if isBridgeCall(tool.name) {
            if let inner = tool.args["name"] ?? tool.args["tool"], !inner.isEmpty, !isBridgeCall(inner) {
                var args: [String: String] = [:]
                for (key, value) in tool.args where key.hasPrefix("arg.") { args[String(key.dropFirst(4))] = value }
                return pillOperation(for: LiveTool(id: tool.id, name: inner, args: args, context: nil, hostLabel: tool.hostLabel))
            }
            if let label = pillHostLabel(tool.hostLabel) { return PillOperation(text: label, specific: true) }
            return PillOperation(text: "Using a connected app", specific: false)
        }
        if let connector = connectorOperation(tool) { return connector }
        if let label = pillHostLabel(tool.hostLabel) { return PillOperation(text: label, specific: true) }
        return builtinOperation(tool)
    }

    /// An agent-authored phase (plugin contract 2) as the pill shows it.
    /// The plugin already strips numbering and drops phases over 6 words /
    /// 48 characters; the client checks again and drops a phase that does
    /// not fit rather than cutting it, as the plugin does.
    static func pillPhase(_ raw: String?) -> String? {
        guard var text = ActivityText.statusMetadata(raw) else { return nil }
        text = text.replacingOccurrences(
            of: #"(?i)^(?:(?:step|phase|stage|part|task)\s*\d+(?:\s*(?:of)\s*\d+)?|\d+\s*of\s*\d+|\(?\d+[.)])\s*[:.\-–]?\s*"#,
            with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".:;,!-–")))
        guard let first = text.first, first.isLetter, text.count <= pillLimit,
              text.range(of: #"(?i)\b(?:phase|step|stage)\s*\d"#, options: .regularExpression) == nil,
              pillGate(text) != nil else { return nil }
        return first.uppercased() + text.dropFirst()
    }

    /// A line another source wrote (on-device narration, a step title) as
    /// the pill may show it: present tense, no outcome claim, fits.
    static func pillAccept(_ raw: String?) -> String? {
        guard let text = ActivityText.accept(raw, limit: pillLimit), !text.hasSuffix("…") else { return nil }
        return pillGate(text)
    }

    /// Calls about running the work rather than the work itself: when one
    /// ends a batch, the pause keeps the line of the call that did the work.
    static func isBookkeeping(_ tool: LiveTool) -> Bool {
        if isBridgeCall(tool.name) {
            guard let inner = tool.args["name"] ?? tool.args["tool"], !inner.isEmpty, !isBridgeCall(inner) else { return true }
            return isBookkeeping(LiveTool(id: tool.id, name: inner))
        }
        return ["todo_list", "todo", "todo_write", "tool_search", "tool_describe", "memory", "memory_save", "save_memory",
                "skill_view", "skills_list", "skill_manage", "process_manage", "process"].contains(tool.name.lowercased())
    }

    // MARK: Safety and fitting

    /// The last check before anything reaches the pill: no mechanical
    /// separators, no command or path syntax, no plan positions, no secret.
    static func pillGate(_ raw: String?) -> String? {
        guard let text = raw?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.count <= pillLimit,
              !text.contains(" · "), !text.contains(" • "), !text.contains(" | "),
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\`$={}<>;|\n")) == nil,
              text.range(of: #"(?i)\b(?:phase|step)\s*\d"#, options: .regularExpression) == nil,
              !SecretMasker.carriesSecret(text) else { return nil }
        return text
    }

    private static let trailingStopwords: Set<String> = [
        "a", "an", "the", "of", "for", "and", "or", "to", "in", "on", "with", "from", "by", "at", "about", "vs",
    ]

    /// `lead` + `object`, cutting the object at a word so the line fits.
    /// A dangling "for"/"the" is dropped with the cut word; nil when not even
    /// one word of the object fits or the result fails the gate.
    static func fitPill(_ lead: String, _ object: String?) -> String? {
        guard let object = object?.trimmingCharacters(in: .whitespaces), !object.isEmpty else { return nil }
        var words = object.split(whereSeparator: \.isWhitespace).map(String.init)
        // A cut that keeps only one word of a longer object ("Reviewing
        // results for artificial") says less than the plain fallback.
        let keep = min(2, words.count)
        while words.count >= keep, !words.isEmpty {
            let candidate = lead + " " + words.joined(separator: " ")
            if candidate.count <= pillLimit { return pillGate(candidate) }
            words.removeLast()
            while let last = words.last, trailingStopwords.contains(last.lowercased())
                    || last.trimmingCharacters(in: CharacterSet(charactersIn: ",:;-–")).isEmpty {
                words.removeLast()
            }
            if let last = words.last { words[words.count - 1] = last.trimmingCharacters(in: CharacterSet(charactersIn: ",:;-–")) }
        }
        return nil
    }

    private static func line(_ lead: String, _ object: String?, or fallback: String) -> PillOperation {
        if let text = fitPill(lead, object) { return PillOperation(text: text, specific: true) }
        return PillOperation(text: fallback, specific: false)
    }

    /// A file name is never cut: whole, or the plain fallback.
    private static func fileLine(_ lead: String, _ name: String?, or fallback: String) -> PillOperation {
        if let name, let text = pillGate(lead + " " + name) { return PillOperation(text: text, specific: true) }
        return PillOperation(text: fallback, specific: false)
    }

    /// Host or tool words as a pill line, cut at a word when long.
    private static func pillWords(_ raw: String?) -> String? {
        guard let text = ActivityText.statusMetadata(raw), text.first?.isLetter == true else { return nil }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = words.first else { return nil }
        if words.count == 1 { return pillGate(first) }
        return fitPill(first, words.dropFirst().joined(separator: " "))
    }

    private static let sensitiveFragments = [
        "secret", "token", "password", "passwd", "credential", "private", "id_rsa", "id_ed25519", "id_ecdsa",
        ".pem", ".key", ".p12", ".p8", "keychain", "cookie", ".netrc", "oauth", "auth.json", "apikey", "api_key",
        ".ssh", ".gnupg", ".aws",
    ]

    /// A file or folder as its last name only, or nil when that name is not
    /// safe to show (secrets, globs, variables, flags, home or root).
    static func safeFileName(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        let leaf = (text as NSString).lastPathComponent
        let lower = leaf.lowercased()
        guard !leaf.isEmpty, leaf != ".", leaf != "..", leaf != "~", leaf.count <= 32, !leaf.hasPrefix("-"),
              leaf.rangeOfCharacter(from: .letters) != nil,
              leaf.rangeOfCharacter(from: CharacterSet(charactersIn: "$`*?{}[]<>|;&=\\\"'@:%\n\t")) == nil,
              !leaf.hasPrefix(" "), !leaf.hasSuffix(" "),
              !(lower == ".env" || lower.hasPrefix(".env.") || lower.hasSuffix(".env")),
              !sensitiveFragments.contains(where: lower.contains),
              !SecretMasker.carriesSecret(leaf) else { return nil }
        return leaf
    }

    /// Plain search words (a query, a literal pattern) or nil when the text
    /// is code, a regular expression, an address or a secret.
    static func plainWords(_ raw: String?) -> String? {
        guard var text = ActivityText.sanitize(raw, limit: 120) else { return nil }
        text = text.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "“", with: "").replacingOccurrences(of: "”", with: "")
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "'` "))
        guard !text.isEmpty, text.rangeOfCharacter(from: .letters) != nil,
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "\\|()[]{}^$*+?<>=;`/")) == nil else { return nil }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The first alternative of a simple regular expression ("system
    /// status|health" -> "system status"), for a fallback line only.
    private static func firstAlternative(_ raw: String?) -> String? {
        guard var text = raw else { return nil }
        text = text.replacingOccurrences(of: #"\(\?[a-z]+\)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\\[bBsSwWd]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[-_ ]?", with: " ").replacingOccurrences(of: "[-_ ]", with: " ")
            .replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
        let first = text.split(separator: "|").first.map(String.init) ?? text
        return plainWords(first)
    }

    private static func host(of raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: CharacterSet(charactersIn: "\"' ")), !raw.isEmpty else { return nil }
        let withScheme = raw.contains("://") ? raw : "https://" + raw
        guard let host = URLComponents(string: withScheme)?.host?.lowercased(), host.contains("."),
              host.rangeOfCharacter(from: .letters) != nil, host.count <= 30 else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private static func isLocalHost(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let withScheme = raw.contains("://") ? raw : "https://" + raw
        guard let host = URLComponents(string: withScheme)?.host?.lowercased() else { return false }
        return host == "localhost" || host.hasPrefix("127.") || host.hasPrefix("192.168.") || host.hasPrefix("10.")
            || host.hasSuffix(".local") || host == "0.0.0.0"
    }

    /// An ssh alias ("pi", "studio", "build-box") may be said; an address may not.
    private static func safeHostAlias(_ raw: String?) -> String? {
        guard var text = raw else { return nil }
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        guard text.range(of: #"^[A-Za-z][A-Za-z0-9-]{0,23}$"#, options: .regularExpression) != nil,
              !SecretMasker.carriesSecret(text) else { return nil }
        return text
    }

    // MARK: Host labels and connectors

    /// The host's label, said as a phrase. A mechanical "list · iCloud" is
    /// rewritten when one side is an action word; otherwise it is dropped.
    static func pillHostLabel(_ raw: String?) -> String? {
        guard let label = ActivityText.statusMetadata(raw) else { return nil }
        for sep in [" · ", " • ", " | ", " - "] where label.contains(sep) {
            let pieces = label.components(separatedBy: sep).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pieces.count == 2 else { return nil }
            for (app, action) in [(pieces[0], pieces[1]), (pieces[1], pieces[0])] {
                let actionWords = action.split(whereSeparator: \.isWhitespace).map(String.init)
                guard let first = actionWords.first, let verb = verbPhrase(first.lowercased()) else { continue }
                let rest = actionWords.dropFirst().joined(separator: " ")
                let object = rest.isEmpty || app.lowercased().contains(rest.lowercased()) ? app : app + " " + rest
                return fitPill(verb, object)
            }
            return nil
        }
        let words = label.lowercased().split { !$0.isLetter }.map(String.init)
        let generic: Set<String> = ["terminal", "shell", "run", "running", "working", "command", "commands", "tool", "execute", "executing", "using"]
        guard let first = words.first, first.hasSuffix("ing"), first.count > 4, !words.allSatisfy(generic.contains) else { return nil }
        return pillWords(label)
    }

    /// `mcp__icloud_ro__mail_search_messages`, or a bridged
    /// `outlook__outlook_list_messages`, as "Searching iCloud mail for Sam".
    static func connectorOperation(_ tool: LiveTool) -> PillOperation? {
        var raw = tool.name
        if raw.lowercased().hasPrefix("mcp__") { raw = String(raw.dropFirst(5)) }
        guard let split = raw.range(of: "__") else { return nil }
        let server = raw[..<split.lowerBound].lowercased()
        let words = raw[split.upperBound...].lowercased().split { $0 == "_" || $0 == "-" || $0 == "." }.map(String.init)
        guard !server.isEmpty, !words.isEmpty else { return nil }
        let provider = server.split { $0 == "_" || $0 == "-" }.compactMap { providers[String($0)] }.first
            ?? words.compactMap { providers[$0] }.first
        var noun = words.compactMap { w in nouns.first { w.hasPrefix($0.key) }?.words }.first
        guard provider != nil || noun != nil else {
            return PillOperation(text: "Using a connected app", specific: false)
        }
        let verb = words.lazy.compactMap { verbPhrase($0) }.first
        if verb == "Sending", let n = noun, n.hasSuffix("s"), n != "files" { noun = String(n.dropLast()) }
        if let provider, let n = noun, provider.lowercased().contains(n) { noun = nil }
        let object = [provider, noun].compactMap { $0 }.joined(separator: " ")
        guard let verb else { return PillOperation(text: fitPill("Using", object) ?? "Using a connected app", specific: provider != nil) }
        let base = fitPill(verb, object) ?? verb
        if verb == "Searching", let query = plainWords(tool.args["query"] ?? tool.args["q"] ?? tool.args["search"] ?? tool.args["text"]),
           let withQuery = fitPill(verb + " " + object + " for", query) {
            return PillOperation(text: withQuery, specific: true)
        }
        return PillOperation(text: base, specific: true)
    }

    // MARK: Built-in tools

    private static func builtinOperation(_ tool: LiveTool) -> PillOperation {
        let name = tool.name.lowercased()
        let a = tool.args
        func arg(_ keys: String...) -> String? {
            keys.lazy.compactMap { a[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        }
        switch name {
        case "todo_list", "todo", "todo_write": return PillOperation(text: "Recording todo list", specific: true)
        case "tool_search": return PillOperation(text: "Looking up tools", specific: true)
        case "tool_describe": return PillOperation(text: "Checking tool details", specific: true)
        case "memory", "memory_save", "save_memory": return PillOperation(text: "Saving to memory", specific: true)
        case "session_search":
            return line("Searching past chats for", plainWords(arg("query", "q")), or: "Searching past chats")
                .withSpecific(true)
        case "delegate_task":
            return PillOperation(text: a["tasks"] != nil ? "Starting helper tasks" : "Starting a helper task", specific: true)
        case "process_manage", "process":
            switch arg("action")?.lowercased() {
            case "kill": return PillOperation(text: "Stopping a background task", specific: true)
            case "write", "submit", "close": return PillOperation(text: "Answering a background task", specific: true)
            default: return PillOperation(text: "Checking a background task", specific: true)
            }
        case "clarify": return PillOperation(text: "Asking you a question", specific: true)
        case "send_message": return PillOperation(text: "Sending a message", specific: true)
        case "cronjob", "schedule", "schedule_task": return PillOperation(text: "Scheduling a job", specific: true)
        case "vision_analyze": return PillOperation(text: "Looking at an image", specific: true)
        case "image_generate": return PillOperation(text: "Creating an image", specific: true)
        case "text_to_speech": return PillOperation(text: "Creating audio", specific: true)
        case "execute_code": return PillOperation(text: "Running a Python script", specific: false)
        case "terminal", "shell", "bash", "run_command": return pillShell(arg("command", "cmd") ?? tool.context)
        case "skill_view":
            return line("Loading", safeFileName(arg("name", "skill")).map { $0 + " skill" }, or: "Loading a skill").withSpecific(true)
        case "skills_list": return PillOperation(text: "Checking skills", specific: true)
        case "skill_manage": return PillOperation(text: "Updating a skill", specific: true)
        case "web_search":
            return line("Looking up", plainWords(arg("query", "q")), or: "Searching the web")
        case "web_extract", "web_fetch", "fetch_url":
            return line("Reading", host(of: arg("url", "urls", "uri")), or: "Reading a web page")
        case "browser_navigate", "browser_open":
            return line("Opening", host(of: arg("url")), or: "Opening a web page")
        case "browser_snapshot", "browser_get_text", "browser_vision": return PillOperation(text: "Reading the page", specific: true)
        case "browser_click": return PillOperation(text: "Clicking on the page", specific: true)
        case "browser_type", "browser_fill": return PillOperation(text: "Typing on the page", specific: true)
        case "read_file", "view_file", "open_file":
            return fileLine("Reading", safeFileName(arg("path", "file_path", "file")), or: "Reading a file")
        case "write_file", "create_file":
            return fileLine("Editing", safeFileName(arg("path", "file_path", "file")), or: "Editing a file")
        case "patch", "edit_file", "apply_patch", "str_replace":
            return fileLine("Editing", safeFileName(arg("path", "file_path", "file")), or: "Editing a file")
        case "search_files", "grep", "find_files":
            let place = safeFileName(arg("path", "dir"))
            if let words = plainWords(arg("pattern", "query", "q")) {
                if let place, let text = fitPill("Searching " + place + " for", words) { return PillOperation(text: text, specific: true) }
                return line("Searching for", words, or: place.map { "Searching " + $0 } ?? "Searching files")
            }
            // A regular expression: its first plain alternative is a guess.
            let guess = firstAlternative(arg("pattern", "query")).flatMap { fitPill("Searching for", $0) }
            return PillOperation(text: guess ?? place.flatMap { fitPill("Searching", $0) } ?? "Searching files", specific: false)
        default: break
        }
        switch kind(of: name) {
        case .shell: return pillShell(arg("command") ?? tool.context)
        case .read: return fileLine("Reading", safeFileName(arg("path", "file_path", "file")), or: "Reading a file")
        case .write: return fileLine("Editing", safeFileName(arg("path", "file_path", "file")), or: "Editing a file")
        case .search: return line("Searching for", plainWords(arg("query", "pattern", "q")), or: "Searching files")
        case .web:
            if let site = host(of: arg("url", "uri")) { return line("Reading", site, or: "Reading a web page") }
            return line("Looking up", plainWords(arg("query", "q")), or: "Searching the web")
        case .list: return fileLine("Looking through", safeFileName(arg("path", "dir")), or: "Looking through records")
        case .skill: return PillOperation(text: "Loading a skill", specific: true)
        case .memory: return PillOperation(text: "Saving to memory", specific: true)
        case .delegate: return PillOperation(text: "Starting a helper task", specific: true)
        case .bridge: return PillOperation(text: "Using a connected app", specific: false)
        case .other:
            let pretty = prettyName(tool.name)
            guard !pretty.isEmpty, let text = fitPill("Using", pretty) else { return PillOperation(text: "Working", specific: false) }
            return PillOperation(text: text, specific: false)
        }
    }

    // MARK: Commands

    /// What a command is doing, named by its object where that is safe
    /// ("Reading launch.sh", "Checking pull requests", "Working on pi").
    /// The command's text itself is never shown.
    static func pillShell(_ command: String?) -> PillOperation {
        guard let command = command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            return PillOperation(text: "Running a command", specific: false)
        }
        let base = shellPhrase(command)
        if let exact = exactShellPhrase(command) { return PillOperation(text: exact, specific: true) }
        if let refined = commandPhrase(command, depth: 0) { return PillOperation(text: refined, specific: true) }
        if let first = steps(command).first?.first, first.hasPrefix("python") {
            return PillOperation(text: "Running a Python script", specific: false)
        }
        let generic: Set<String> = ["Running a command", "Running a script", "Running a project task"]
        return PillOperation(text: base, specific: !generic.contains(base))
    }

    /// What a command worked with, for one whose action has no name of its
    /// own ("the repository", "background services").
    static func commandSubject(_ command: String?) -> (text: String, search: Bool)? {
        guard let command, !command.isEmpty else { return nil }
        if command.contains("re.search(") || command.contains("re.findall("), command.contains("glob") || command.contains("open(") {
            return ("files", true)
        }
        let subjects: [String: String] = [
            "git": "the repository", "gh": "GitHub", "launchctl": "background services", "systemctl": "background services",
            "docker": "containers", "docker-compose": "containers", "brew": "installed packages", "npm": "project packages",
            "pip": "project packages", "uv": "project packages", "sqlite3": "a database", "crontab": "scheduled jobs",
        ]
        return steps(command).lazy.compactMap { subjects[$0.first ?? ""] }.first.map { ($0, false) }
    }

    /// shellPhrase's own exact cases (waits, counts, system checks, test and
    /// build runs), which already read the way the reference design's lines do.
    private static func exactShellPhrase(_ command: String) -> String? {
        let base = shellPhrase(command)
        let exact = base.hasPrefix("Waiting") || base.hasPrefix("Counting") || base == "Checking test results"
            || base == "Building the project" || base == "Running exit check"
            || ["Checking system details", "Checking system architecture", "Checking uptime", "Checking memory",
                "Checking disk space", "Checking software version"].contains(base)
        return exact ? base : nil
    }

    /// Splits a command into words, keeping quoted text together.
    private static func shellWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var hasWord = false
        for ch in text {
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
            } else if ch == "'" || ch == "\"" {
                quote = ch; hasWord = true
            } else if ch.isWhitespace {
                if hasWord || !current.isEmpty { words.append(current); current = ""; hasWord = false }
            } else {
                current.append(ch)
            }
        }
        if hasWord || !current.isEmpty { words.append(current) }
        return words
    }

    /// The steps of a compound command in order, each the first program of
    /// its pipeline with redirections removed, skipping setup (`cd`, `echo`,
    /// variable assignments), shell keywords and heredoc bodies.
    private static func steps(_ raw: String) -> [[String]] {
        // A heredoc body is data, not commands.
        var command = raw
        if let marker = command.range(of: "<<"), let newline = command[marker.upperBound...].firstIndex(of: "\n") {
            command = String(command[..<newline])
        }
        var groups: [String] = []
        var current = ""
        var quote: Character?
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if let q = quote {
                current.append(ch); if ch == q { quote = nil }
            } else if ch == "'" || ch == "\"" {
                quote = ch; current.append(ch)
            } else if ch == ";" || ch == "\n" || (ch == "&" && i + 1 < chars.count && chars[i + 1] == "&")
                        || (ch == "|" && i + 1 < chars.count && chars[i + 1] == "|") {
                groups.append(current); current = ""
                if ch == "&" || ch == "|" { i += 1 }
            } else {
                current.append(ch)
            }
            i += 1
        }
        groups.append(current)
        let setup: Set<String> = ["cd", "export", "source", ".", "set", "echo", "printf", "true", "false", "sleep",
                                  "unset", "alias", "pushd", "popd", "eval", "exit", "wait", "clear", "read", "local",
                                  "trap", "shift", "return", "break", "continue", ":"]
        let wrappers: Set<String> = ["sudo", "env", "time", "nohup", "command", "exec", "nice", "caffeinate",
                                     "do", "then", "else", "{", "(", "!"]
        let controls: Set<String> = ["for", "while", "until", "if", "elif", "case", "done", "fi", "esac", "}", ")", "function"]
        var out: [[String]] = []
        for group in groups {
            let pipeline = splitPipeline(group)
            guard let first = pipeline.first else { continue }
            var words: [String] = []
            var dropNext = false
            for word in shellWords(first) {
                if dropNext { dropNext = false; continue }
                // Redirections ("2>/dev/null", "> out.txt", "&>log") are not arguments.
                if word.range(of: #"^[0-9&]*[<>]"#, options: .regularExpression) != nil {
                    if word.range(of: #"^[0-9&]*[<>]+&?$"#, options: .regularExpression) != nil { dropNext = true }
                    continue
                }
                if word == "&" { continue }
                words.append(word)
            }
            while let w = words.first, wrappers.contains(w) || (w.contains("=") && !w.hasPrefix("-") && !w.contains("/")) {
                words.removeFirst()
            }
            if words.first == "timeout", words.count > 2 { words.removeFirst(2) }
            guard let raw = words.first, !raw.hasPrefix("-"), !raw.hasPrefix("$"), !raw.hasPrefix("#") else { continue }
            let program = (raw as NSString).lastPathComponent
            guard !program.isEmpty, !controls.contains(program), !setup.contains(program) else { continue }
            words[0] = raw.hasPrefix("./") ? raw : program
            out.append(words)
        }
        return out
    }

    /// Splits on single `|` outside quotes.
    private static func splitPipeline(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?
        for ch in text {
            if let q = quote {
                current.append(ch); if ch == q { quote = nil }
            } else if ch == "'" || ch == "\"" {
                quote = ch; current.append(ch)
            } else if ch == "|" {
                parts.append(current); current = ""
            } else {
                current.append(ch)
            }
        }
        parts.append(current)
        return parts.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func positional(_ args: ArraySlice<String>, valueFlags: Set<String> = []) -> [String] {
        var out: [String] = []
        var skip = false
        for arg in args {
            if skip { skip = false; continue }
            if arg.hasPrefix("-") { if valueFlags.contains(arg) { skip = true }; continue }
            out.append(arg)
        }
        return out
    }

    private static func commandPhrase(_ command: String, depth: Int) -> String? {
        guard depth < 3 else { return nil }
        let all = steps(command)
        // A quick identity check ("hostname; docker ps") is not the point.
        let trivial: Set<String> = ["hostname", "whoami", "id", "date", "pwd", "uname", "tty", "groups", "mkdir"]
        for words in all where !trivial.contains(words.first ?? "") {
            if let phrase = stepPhrase(words, depth: depth) { return phrase }
        }
        for words in all {
            if let phrase = stepPhrase(words, depth: depth) { return phrase }
        }
        return nil
    }

    private static func stepPhrase(_ words: [String], depth: Int) -> String? {
        guard let program = words.first?.lowercased() else { return nil }
        let args = words.dropFirst()
        let flags = Set(args.filter { $0.hasPrefix("-") })
        let pos = positional(args)
        func file(_ raw: String?) -> String? { safeFileName(raw) }
        func say(_ lead: String, _ object: String?, _ fallback: String) -> String { fitPill(lead, object) ?? fallback }
        if program.hasPrefix("./") || program.hasSuffix(".sh") || program.hasSuffix(".py") {
            return file(program).flatMap { fitPill("Running", $0) }
        }
        switch program {
        case "git":
            var rest = Array(args)
            while let first = rest.first, first == "-C" || first == "-c" { rest.removeFirst(min(2, rest.count)) }
            let sub = positional(rest[...]).first ?? ""
            switch sub {
            case "status": return "Checking repository status"
            case "log", "shortlog", "reflog": return "Reviewing commit history"
            case "diff", "show": return "Reviewing changes"
            case "add", "commit": return "Committing changes"
            case "push": return "Pushing changes"
            case "pull", "fetch": return "Syncing the repository"
            case "clone": return "Cloning a repository"
            case "checkout", "switch": return "Switching branches"
            case "branch": return "Checking branches"
            case "merge", "rebase", "cherry-pick": return "Merging changes"
            case "restore": return "Restoring files"
            case "reset": return "Resetting the working copy"
            case "revert": return "Reverting changes"
            case "stash": return "Stashing changes"
            case "blame": return "Reviewing file history"
            case "tag": return "Checking tags"
            case "worktree": return "Checking worktrees"
            default: return "Checking the repository"
            }
        case "gh":
            let p = positional(args, valueFlags: ["-R", "--repo", "-L", "--limit", "--json", "-q", "--jq", "-s", "--state", "-B", "--base", "-t", "--title", "-b", "--body"])
            let number = p.dropFirst(2).first { $0.allSatisfy(\.isNumber) }
            let which = number.map { "pull request " + $0 } ?? "a pull request"
            switch (p.first ?? "", p.dropFirst().first ?? "") {
            case ("pr", "list"), ("pr", "status"): return "Checking pull requests"
            case ("pr", "view"), ("pr", "diff"), ("pr", "checks"), ("pr", "review"): return "Reviewing " + which
            case ("pr", "merge"): return "Merging " + which
            case ("pr", "create"): return "Opening a pull request"
            case ("pr", "checkout"): return "Checking out " + which
            case ("pr", "comment"): return "Commenting on " + which
            case ("pr", _): return "Checking pull requests"
            case ("run", "rerun"): return "Rerunning a build"
            case ("run", _), ("workflow", _): return "Checking build status"
            case ("issue", "view"): return number.map { "Reading issue " + $0 } ?? "Reading an issue"
            case ("issue", "create"): return "Opening an issue"
            case ("issue", _): return "Checking issues"
            case ("release", _): return "Checking releases"
            case ("repo", _): return "Checking the repository"
            default: return "Checking GitHub"
            }
        case "cat", "less", "more", "bat", "nl", "head", "tail":
            let p = positional(args, valueFlags: ["-n", "-c"])
            guard let name = file(p.last) else { return nil }
            return say(program == "tail" && (flags.contains("-f") || flags.contains("-F")) ? "Watching" : "Reading", name, "Reading a file")
        case "sed", "awk":
            let target = file(pos.count > 1 ? pos.last : nil)
            if flags.contains(where: { $0.hasPrefix("-i") }) { return say("Editing", target, "Editing a file") }
            return target.flatMap { fitPill("Reading", $0) }
        case "ls", "tree", "eza", "exa":
            if let target = file(pos.last), pos.count == 1, target.contains("."), !target.hasPrefix(".") {
                return say("Checking", target, "Checking a file")
            }
            return say("Looking through", file(pos.last), "Listing files")
        case "uname", "arch", "sw_vers", "sysctl", "nproc", "lscpu": return "Checking system details"
        case "arp": return "Checking the network"
        case "route", "netstat-nr": return "Checking network settings"
        case "dns-sd", "avahi-browse": return "Browsing the network"
        case "mdls", "getfattr": return say("Checking", file(pos.last), "Checking file details")
        case "find", "fd", "mdfind", "locate":
            if let i = args.firstIndex(where: { $0 == "-name" || $0 == "-iname" }), args.index(after: i) < args.endIndex {
                let pattern = args[args.index(after: i)].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if pattern.hasPrefix("*."), let ext = pattern.split(separator: ".").last, ext.allSatisfy(\.isLetter), ext.count <= 6 {
                    return "Finding ." + ext + " files"
                }
                if let name = file(pattern) { return say("Finding", name, "Finding files") }
            }
            return say("Finding files in", file(pos.first), "Finding files")
        case "grep", "rg", "ag", "ack", "egrep", "fgrep":
            let p = positional(args, valueFlags: ["-e", "-f", "-A", "-B", "-C", "-m", "-g", "--glob", "-t", "--type", "--include", "--exclude"])
            if let words = plainWords(p.first) { return say("Searching for", words, "Searching files") }
            return "Searching files"
        case "curl", "wget", "http", "xh":
            let target = args.first { $0.contains("://") } ?? pos.first
            if isLocalHost(target) { return "Checking a local server" }
            return host(of: target).flatMap { fitPill("Fetching", $0) } ?? "Fetching data from the web"
        case "ssh", "mosh":
            let p = positional(args, valueFlags: ["-i", "-p", "-o", "-l", "-J", "-F", "-L", "-R", "-D", "-W", "-b", "-c", "-E", "-S"])
            guard let target = p.first else { return nil }
            let alias = safeHostAlias(target)
            let remote = p.dropFirst().joined(separator: " ")
            if !remote.isEmpty, let inner = commandPhrase(remote, depth: depth + 1) ?? exactShellPhrase(remote) {
                return pillGate(inner + (alias.map { " on " + $0 } ?? " remotely")) ?? inner
            }
            return alias.map { "Working on " + $0 } ?? "Working on another machine"
        case "scp", "rsync", "sftp": return "Copying files"
        case "python", "python3", "pypy", "uv", "poetry", "pipenv":
            var rest = Array(args)
            if program == "uv" || program == "poetry" || program == "pipenv", rest.first == "run" { rest.removeFirst() }
            if let i = rest.firstIndex(of: "-m"), i + 1 < rest.count {
                switch rest[i + 1] {
                case "pytest", "unittest": return "Running tests"
                case "pip": return rest.contains("install") ? "Installing packages" : "Checking installed packages"
                case "http.server": return "Starting a web server"
                case "json.tool": return "Reading JSON"
                default: return file(rest[i + 1]).flatMap { fitPill("Running", $0) }
                }
            }
            if rest.contains("-c") { return nil }
            return positional(rest[...]).first.flatMap(file).flatMap { fitPill("Running", $0) }
        case "node", "ruby", "bash", "sh", "zsh", "deno", "bun", "perl", "osascript", "swift":
            if program == "osascript" { return "Running AppleScript" }
            if flags.contains("-c") || flags.contains("-e") { return nil }
            if program == "swift" {
                switch pos.first {
                case "run": return "Running the Swift package"
                case "package": return "Checking the Swift package"
                default: break
                }
                return nil
            }
            guard let script = pos.first, script.contains(".") || script.contains("/") else { return nil }
            return file(script).flatMap { fitPill("Running", $0) }
        case "npm", "pnpm", "yarn":
            if pos.first == "run", let script = file(pos.dropFirst().first) { return say("Running", script + " script", "Running a project task") }
            if pos.first == "start" || pos.first == "dev" { return "Starting the app" }
            return nil
        case "make":
            return file(pos.first).flatMap { fitPill("Running", $0 + " task") }
        case "docker", "podman":
            let p = pos
            let sub = p.first == "compose" ? p.dropFirst().first ?? "" : p.first ?? ""
            switch sub {
            case "ps", "ls": return "Checking containers"
            case "logs": return "Reading container logs"
            case "up", "start", "run": return "Starting containers"
            case "down", "stop", "rm": return "Stopping containers"
            case "restart": return "Restarting a container"
            case "build": return "Building a container image"
            case "exec": return "Working in a container"
            case "pull": return "Downloading a container image"
            case "images": return "Checking container images"
            default: return "Checking containers"
            }
        case "systemctl":
            let p = pos.filter { $0 != "--user" }
            let unit = file(p.dropFirst().first).map { $0.replacingOccurrences(of: ".service", with: "") }
            switch p.first ?? "" {
            case "status", "is-active", "is-enabled", "show": return say("Checking", unit.map { $0 + " service" }, "Checking a service")
            case "restart", "reload": return say("Restarting", unit, "Restarting a service")
            case "start", "enable": return say("Starting", unit, "Starting a service")
            case "stop", "disable": return say("Stopping", unit, "Stopping a service")
            default: return "Checking services"
            }
        case "launchctl":
            switch pos.first ?? "" {
            case "list", "print": return "Checking services"
            case "kickstart", "start": return "Restarting a service"
            case "bootout", "stop", "unload", "remove", "disable": return "Stopping a service"
            case "load", "bootstrap", "enable": return "Starting a service"
            default: return "Checking services"
            }
        case "journalctl":
            if let i = args.firstIndex(where: { $0 == "-u" || $0 == "--unit" }), args.index(after: i) < args.endIndex,
               let unit = file(args[args.index(after: i)])?.replacingOccurrences(of: ".service", with: "") {
                return say("Reading", unit + " logs", "Reading service logs")
            }
            return "Reading system logs"
        case "log": return pos.first == "show" || pos.first == "stream" ? "Reading system logs" : nil
        case "brew":
            switch pos.first ?? "" {
            case "install", "upgrade", "reinstall": return say("Installing", pos.dropFirst().first.flatMap(file), "Installing packages")
            case "list", "info", "search", "outdated", "deps": return "Checking installed packages"
            case "services": return "Checking services"
            case "update": return "Updating Homebrew"
            case "uninstall", "remove": return "Removing a package"
            default: return "Checking Homebrew"
            }
        case "pip", "pip3":
            if pos.first == "install" { return say("Installing", pos.dropFirst().first.flatMap(file), "Installing packages") }
            return "Checking installed packages"
        case "ps", "pgrep", "top", "htop": return "Checking running processes"
        case "kill", "pkill", "killall": return "Stopping a process"
        case "lsof": return flags.contains("-i") ? "Checking network ports" : "Checking open files"
        case "netstat", "ss": return "Checking network ports"
        case "ping": return say("Checking connection to", safeHostAlias(pos.first) ?? host(of: pos.first), "Checking the connection")
        case "nc", "telnet": return "Checking a connection"
        case "dig", "nslookup", "host": return say("Looking up", host(of: pos.first), "Looking up a domain")
        case "du": return "Checking disk usage"
        case "tailscale": return "Checking Tailscale"
        case "date", "cal": return "Checking the time"
        case "whoami", "id", "groups": return "Checking the user account"
        case "hostname", "scutil": return "Checking the host name"
        case "which", "whereis", "type": return "Checking installed tools"
        case "mkdir": return "Creating a folder"
        case "touch": return say("Creating", file(pos.first), "Creating a file")
        case "rm", "trash", "rmdir": return pos.count == 1 ? say("Removing", file(pos.first), "Removing files") : "Removing files"
        case "cp": return pos.count == 2 ? say("Copying", file(pos.first), "Copying files") : "Copying files"
        case "mv": return pos.count == 2 ? say("Moving", file(pos.first), "Moving files") : "Moving files"
        case "chmod", "chown", "xattr": return "Changing file permissions"
        case "ln": return "Linking files"
        case "open":
            if let i = args.firstIndex(of: "-a"), args.index(after: i) < args.endIndex { return say("Opening", file(args[args.index(after: i)]), "Opening an app") }
            if let target = pos.first, target.contains("://") { return say("Opening", host(of: target), "Opening a web page") }
            return say("Opening", file(pos.first), "Opening a file")
        case "shortcuts": return pos.first == "run" ? say("Running", file(pos.dropFirst().first).map { $0 + " shortcut" }, "Running a shortcut") : "Checking shortcuts"
        case "defaults": return pos.first == "write" || pos.first == "delete" ? "Changing settings" : "Reading settings"
        case "plutil": return "Reading settings"
        case "sqlite3", "psql", "mysql", "duckdb": return say("Querying", file(pos.first), "Querying a database")
        case "jq", "yq": return say("Reading", file(pos.dropFirst().first), "Reading JSON")
        case "tar":
            let extracting = flags.contains { $0.contains("x") } || args.first?.contains("x") == true
            return extracting ? "Unpacking files" : "Packing files"
        case "unzip", "gunzip", "7z", "unxz": return say("Unpacking", file(pos.first), "Unpacking files")
        case "zip", "gzip", "xz": return "Packing files"
        case "xcrun":
            switch pos.first ?? "" {
            case "simctl": return "Checking simulators"
            case "notarytool", "stapler": return "Checking notarization"
            case "altool": return "Uploading the app"
            case "xctrace": return "Recording a trace"
            default: return "Running Xcode tools"
            }
        case "xcodebuild":
            if flags.contains("-list") { return "Checking Xcode schemes" }
            if flags.contains("-showBuildSettings") { return "Reading build settings" }
            return nil
        case "swiftc": return "Compiling Swift"
        case "hermes":
            switch pos.first ?? "" {
            case "cron": return "Checking scheduled jobs"
            case "plugins": return "Checking Hermes plugins"
            case "skills": return "Checking skills"
            case "sessions": return "Checking Hermes sessions"
            case "gateway": return pos.contains("restart") ? "Restarting the gateway" : "Checking the gateway"
            case "mcp": return "Checking connected apps"
            default: return "Checking Hermes"
            }
        case "crontab": return "Checking scheduled jobs"
        case "printenv": return "Checking the environment"
        case "security": return "Checking the keychain"
        case "codesign", "spctl": return "Checking code signature"
        case "diff", "cmp", "comm": return "Comparing files"
        case "file", "stat", "wc", "md5", "shasum", "sha256sum": return say("Checking", file(pos.last), "Checking a file")
        case "say": return "Speaking aloud"
        case "pmset": return "Checking power settings"
        case "networksetup", "ifconfig", "ipconfig": return "Checking network settings"
        case "system_profiler", "ioreg": return "Checking hardware details"
        case "softwareupdate": return "Checking software updates"
        case "mas": return "Checking App Store apps"
        default: return nil
        }
    }
}

private extension LiveStatus.PillOperation {
    func withSpecific(_ value: Bool) -> Self { var copy = self; copy.specific = value; return copy }
}

/// Visual transition policy only. The existing StatusHold still owns the
/// operation readability dwell, and Hermes still owns all execution state.
enum StatusPillPresentation {
    // Standard 200ms enter/exit text transition for live status updates.
    static let transitionDuration: TimeInterval = 0.20
    /// The widest status text: the reference design's 274 pt bubble (layout width - 2 x 56 -
    /// 16 on a 402 pt screen) less StatusGlass's 2 x 14 pt padding. The old
    /// 196 pt cap cut lines the reference design would show whole.
    static let maxTextWidth: CGFloat = 246

    /// A line that ends (the turn is over, the request answered) animates
    /// away on the shared fraction instead of snapping, unless Reduce Motion
    /// is on. It still starts at once: it never waits behind a queued line.
    static func shrinksToEmpty(from current: String, to next: String, reduceMotion: Bool) -> Bool {
        !reduceMotion && next.isEmpty && !current.isEmpty
    }

    /// A vanished or actionable status must not wait behind queued paint.
    /// The compaction state likewise has its own existing immediate policy.
    static func shouldSnap(from current: String, to next: String, reduceMotion: Bool) -> Bool {
        reduceMotion || next.isEmpty
            || StatusHold.isUrgent(next) || StatusHold.isUrgent(current)
            || next == LiveStatus.collectingThoughts || current == LiveStatus.collectingThoughts
    }
}

/// Monotonic, send-armed foreground grace window that smooths brief
/// transient reconnect flashes right after a send without ever hiding
/// real offline states, exhausted errors, approvals, or stop actions.
struct ForegroundGrace: Equatable {
    static let defaultDuration: Duration = .seconds(2.5)
    private var deadline: ContinuousClock.Instant?

    mutating func arm(now: ContinuousClock.Instant = .now, duration: Duration = Self.defaultDuration) {
        deadline = now.advanced(by: duration)
    }

    mutating func clear() {
        deadline = nil
    }

    func isActive(now: ContinuousClock.Instant = .now, inForeground: Bool) -> Bool {
        guard inForeground, let deadline else { return false }
        return now < deadline
    }
}

/// Keeps a changing status from flickering: a line stays up for a short
/// moment before the next replaces it, and only the latest waiting line
/// is shown. Clearing is never held: an ended run must not leave a stale
/// line behind.
struct StatusHold {
    static let dwell: TimeInterval = 1.4
    static let genericSettle: TimeInterval = 1.6
    private var genericSince: Date?
    private var monotonicShownAt: ContinuousClock.Instant?
    private var monotonicGenericSince: ContinuousClock.Instant?

    static func isGeneric(_ line: String) -> Bool { line == "Thinking" || line == "Writing" || line == LiveStatus.responding }

    /// Lines that must never wait behind a dwell: a state that needs
    /// The person, and the stop they asked for.
    static func isUrgent(_ line: String) -> Bool {
        line == "Waiting for your answer" || line == "Stopping"
    }

    private(set) var shown: String?
    private var shownAt: Date = .distantPast

    enum Decision: Equatable {
        case show
        case wait(TimeInterval)
        case unchanged
    }

    mutating func offer(_ label: String?, now: Date) -> Decision {
        if label.map(Self.isGeneric) != true { genericSince = nil }
        guard let label else {
            let changed = shown != nil
            shown = nil
            monotonicShownAt = nil
            monotonicGenericSince = nil
            return changed ? .show : .unchanged
        }
        if label == shown { return .unchanged }
        guard let current = shown else { shown = label; shownAt = now; return .show }
        // An urgent line shows at once, and the line that follows it
        // (the work resuming after the person answers) is not held behind
        // the urgent line's dwell either.
        if Self.isUrgent(label) || Self.isUrgent(current)
            || label == LiveStatus.collectingThoughts || current == LiveStatus.collectingThoughts {
            shown = label; shownAt = now; return .show
        }
        let elapsed = now.timeIntervalSince(shownAt)
        if !Self.isGeneric(current) || Self.isGeneric(label) {
            var remaining = Self.dwell - elapsed
            if Self.isGeneric(label) {
                let since = genericSince ?? now
                genericSince = since
                remaining = max(Self.genericSettle - elapsed, 0.45 - now.timeIntervalSince(since))
            }
            if remaining > 0 { return .wait(remaining) }
        }
        shown = label; shownAt = now; return .show
    }

    /// Monotonic-clock offer immune to wall-clock adjustments.
    mutating func offer(_ label: String?, monotonicNow now: ContinuousClock.Instant) -> Decision {
        if label.map(Self.isGeneric) != true { monotonicGenericSince = nil }
        guard let label else {
            let changed = shown != nil
            shown = nil
            monotonicShownAt = nil
            monotonicGenericSince = nil
            return changed ? .show : .unchanged
        }
        if label == shown { return .unchanged }
        guard let current = shown else { shown = label; monotonicShownAt = now; return .show }
        if Self.isUrgent(label) || Self.isUrgent(current)
            || label == LiveStatus.collectingThoughts || current == LiveStatus.collectingThoughts {
            shown = label; monotonicShownAt = now; return .show
        }
        let elapsed = Self.seconds(since: monotonicShownAt ?? now, to: now)
        if !Self.isGeneric(current) || Self.isGeneric(label) {
            var remaining = Self.dwell - elapsed
            if Self.isGeneric(label) {
                let since = monotonicGenericSince ?? now
                monotonicGenericSince = since
                remaining = max(Self.genericSettle - elapsed, 0.45 - Self.seconds(since: since, to: now))
            }
            if remaining > 0 { return .wait(remaining) }
        }
        shown = label; monotonicShownAt = now; return .show
    }

    /// Takes a line that was waiting.
    mutating func release(_ label: String, now: Date) { genericSince = nil; shown = label; shownAt = now }

    /// Takes a line that was waiting using the monotonic clock.
    mutating func release(_ label: String, monotonicNow now: ContinuousClock.Instant) {
        monotonicGenericSince = nil; shown = label; monotonicShownAt = now
    }

    private static func seconds(since earlier: ContinuousClock.Instant, to later: ContinuousClock.Instant) -> TimeInterval {
        let d = earlier.duration(to: later)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
}
