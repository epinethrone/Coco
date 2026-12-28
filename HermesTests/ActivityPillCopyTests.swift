import Foundation
import Testing
import UIKit
@testable import Hermes

// The chat status pill, held to the reference design: one shared phrase for the running call
// that names its object, the agent's phase where it is current, a calm line
// through the pauses of an open turn, and no stuck or stale state. Fixtures
// are invented; the shapes follow the installed host's frames (v1.1.1 tool
// names, the tool_call bridge, plugin contract 2).

@Suite("Activity pill: the shared phrase")
@MainActor
struct ActivityPillPhraseTests {
    private func tool(_ name: String, _ args: [String: String] = [:], label: String? = nil, progress: String? = nil) -> LiveTool {
        LiveTool(id: "t", name: name, args: args, context: nil, hostLabel: label, progress: progress)
    }

    private func line(_ tool: LiveTool) -> String? { LiveStatus.pillOperation(for: tool)?.text }

    private func bridged(_ calls: [[String: Any]]) -> LiveTool {
        HermesChat.liveTool(id: "b", name: "tool_call", payload: ["args": ["calls": calls]])
    }

    @Test("Realistic queries and files name their object and fit the pill")
    func queriesAndFiles() throws {
        #expect(line(tool("web_search", ["query": "Copilot Pro trial"])) == "Looking up Copilot Pro trial")
        #expect(line(tool("web_search", ["query": "AI pro plan free trial 2026"])) == "Looking up AI pro plan free trial 2026")
        // Cut at a word, never mid-word and never with an ellipsis.
        let long = try #require(line(tool("web_search", ["query": "artificial intelligence breakthroughs announcements this week"])))
        #expect(long == "Looking up artificial intelligence")
        #expect(line(tool("read_file", ["path": "/Users/someone/Projects/app/GOAL.md"])) == "Reading GOAL.md")
        #expect(line(tool("patch", ["path": "scripts/env.sh"])) == "Editing env.sh")
        #expect(line(tool("search_files", ["pattern": "helper", "path": "scripts"])) == "Searching scripts for helper")
        #expect(line(tool("web_extract", ["urls": "https://www.example.com/a?b=c"])) == "Reading example.com")
        #expect(line(tool("skill_view", ["name": "github-pr-merge-watch"])) == "Loading github-pr-merge-watch skill")
    }

    @Test("A regular expression is only a guess, so better words may replace it")
    func patternsAreGuesses() throws {
        let guess = try #require(LiveStatus.pillOperation(for: tool("search_files", ["pattern": "system status|health"])))
        #expect(guess.text == "Searching for system status")
        #expect(!guess.specific)
        let plain = try #require(LiveStatus.pillOperation(for: tool("search_files", ["pattern": "coach-connector-heal"])))
        #expect(plain.text == "Searching for coach-connector-heal")
        #expect(plain.specific)
    }

    @Test("Commands are described by what they do, never echoed")
    func commands() {
        let cases: [(String, String)] = [
            ("cd ~/Projects/app && git status", "Checking repository status"),
            ("git fetch -q origin; git log --oneline -3 origin/main", "Syncing the repository"),
            ("gh pr list -R owner/repo --state open -L 50", "Checking pull requests"),
            ("gh pr merge 12 --squash", "Merging pull request 12"),
            ("ssh -o BatchMode=yes pi@192.168.1.20 'hostname; docker ps --format {{.Names}}'", "Checking containers remotely"),
            ("ssh pi 'systemctl status backup.service'", "Checking backup service on pi"),
            ("ssh -o BatchMode=yes admin@10.0.0.20", "Working on another machine"),
            ("cat ~/notes/GOAL.md | head -20", "Reading GOAL.md"),
            ("tail -f /var/log/app.log", "Watching app.log"),
            ("curl -s -H 'Authorization: Bearer abc123' https://api.example.com/v1/items", "Fetching api.example.com"),
            ("find . -name '*.swift' | wc -l", "Counting Swift files"),
            ("sleep 15", "Waiting 15 seconds"),
            ("python3 scripts/report.py --since 2d", "Running report.py"),
            ("command -v jq; cd ~/work && bash -n merge.sh && bash merge.sh 166", "Running merge.sh"),
            ("launchctl print gui/501/com.example.agent | grep state", "Checking services"),
            ("ps -axo pid,ppid,command | grep login", "Checking running processes"),
            ("tailscale status 2>&1 | head -20; echo ====; ssh pi hostname", "Checking Tailscale"),
            ("uname -m; sysctl -n machdep.cpu.brand_string", "Checking system details"),
        ]
        for (command, expected) in cases {
            #expect(LiveStatus.pillShell(command).text == expected, "\(command)")
        }
    }

    @Test("A command that names nothing says so plainly and is not specific")
    func plainCommands() {
        let echo = LiveStatus.pillShell("echo disposable-check")
        #expect(echo.text == "Running a command")
        #expect(!echo.specific)
        let heredoc = LiveStatus.pillShell("cd ~/work && python3 - <<'EOF'\nimport json\nprint(json.dumps({}))\nEOF")
        #expect(heredoc.text == "Running a Python script")
        #expect(!heredoc.specific)
        #expect(LiveStatus.pillOperation(for: tool("execute_code", ["code": "import os\nprint(os.listdir('/Users/someone'))"]))?.text
                == "Running a Python script")
    }

    @Test("Private paths, secrets and raw commands never reach the pill")
    func privacy() {
        #expect(line(tool("read_file", ["path": "/Users/someone/.env"])) == "Reading a file")
        #expect(line(tool("read_file", ["path": "/Users/someone/.ssh/id_ed25519"])) == "Reading a file")
        #expect(LiveStatus.pillShell("cat ~/.aws/credentials").text != "Reading credentials")
        #expect(LiveStatus.pillShell("ls -la ~/.ssh/").text == "Listing files")
        let commands = [
            "rm -rf /Users/someone/secret-project", "export TOKEN=abc123def456ghi789jkl012mno345 && ./deploy.sh",
            "curl -u admin:hunter2 https://10.0.0.5:8443/api", "cat /etc/hosts | grep -v '#'",
            "for n in $(gh pr list --json number --jq '.[].number'); do gh pr view $n; done",
        ]
        for command in commands {
            let text = LiveStatus.pillShell(command).text
            #expect(!text.contains("/") && !text.contains("$") && !text.contains("~") && !text.contains("hunter2")
                    && !text.contains("TOKEN") && !text.contains("secret"), "\(command) -> \(text)")
        }
    }

    @Test("Connectors and the tool_call bridge read as plain words")
    func connectors() {
        #expect(line(tool("mcp__icloud_ro__mail_search_messages", ["query": "Sam invoice"])) == "Searching iCloud mail for Sam invoice")
        #expect(line(tool("mcp__icloud__list_events", label: "list • iCloud")) == "Checking iCloud calendar")
        #expect(line(tool("mcp__whatsapp__send_message")) == "Sending WhatsApp message")
        let outlook = bridged([["name": "outlook__outlook_list_messages", "arguments": ["folder": "inbox", "limit": 20]]])
        #expect(LiveStatus.pillOperation(for: outlook)?.text == "Checking Outlook messages")
        let past = bridged([["name": "session_search", "arguments": ["query": "missing backup file", "limit": 5]]])
        #expect(LiveStatus.pillOperation(for: past)?.text == "Searching past chats for missing backup")
        #expect(line(tool("tool_search", ["queries": "mail search"])) == "Looking up tools")
        #expect(line(tool("tool_describe", ["names": "outlook__outlook_read_message"])) == "Checking tool details")
        #expect(line(tool("tool_call")) == "Using a connected app")
    }

    @Test("Mechanical 'app · action' labels are rewritten or dropped, never shown")
    func mechanicalLabels() {
        #expect(line(tool("something_odd", label: "list • iCloud")) == "Checking iCloud")
        #expect(line(tool("something_odd", label: "Gmail · Search mail")) == "Searching Gmail")
        let unresolved = line(tool("something_odd", label: "iCloud · Widgets"))
        #expect(unresolved == "Using something odd")
        for label in ["iCloud · list", "Notes • update", "Files | download", "Terminal · Run"] {
            let text = line(tool("x_tool", label: label)) ?? ""
            #expect(!text.contains("·") && !text.contains("•") && !text.contains("|"), "\(label) -> \(text)")
        }
    }

    @Test("The work-intent declaration is hidden, direct, plugin-named or bridged")
    func hiddenDeclaration() {
        #expect(LiveStatus.pillOperation(for: tool("declare_work_intent")) == nil)
        #expect(LiveStatus.pillOperation(for: tool("coco-work-intent:declare_work_intent")) == nil)
        let wrapped = bridged([["name": "declare_work_intent", "arguments": ["title": "Fix the build", "phase": "Checking build"]]])
        #expect(LiveStatus.isHiddenTool(wrapped))
        #expect(LiveStatus.pillOperation(for: wrapped) == nil)
        let mixed = bridged([["name": "declare_work_intent", "arguments": ["phase": "Reading notes"]],
                             ["name": "read_file", "arguments": ["path": "/Users/someone/notes.md"]]])
        #expect(!LiveStatus.isHiddenTool(mixed))
        #expect(LiveStatus.pillOperation(for: mixed)?.text == "Reading notes.md")
    }

    @Test("Agent phases are shown as written, never with plan numbers or paths")
    func phases() {
        #expect(LiveStatus.pillPhase("Checking build status") == "Checking build status")
        #expect(LiveStatus.pillPhase("Step 2: reviewing project") == "Reviewing project")
        #expect(LiveStatus.pillPhase("Reading /etc/hosts") == nil)
        #expect(LiveStatus.pillPhase("Comparing six different router models side by side") == nil)
        #expect(LiveStatus.pillPhase("Reviewing phase 2 notes") == nil)
    }

    @Test("Bookkeeping never takes over the pause from the call that did the work")
    func bookkeepingCalls() {
        for name in ["todo_list", "tool_search", "skill_view"] { #expect(LiveStatus.isBookkeeping(tool(name))) }
        #expect(LiveStatus.isBookkeeping(tool("tool_call", ["name": "skill_view"])))
        for name in ["read_file", "terminal", "web_search"] { #expect(!LiveStatus.isBookkeeping(tool(name))) }
        #expect(!LiveStatus.isBookkeeping(tool("tool_call", ["name": "read_file"])))
    }

    @Test("Every line fits the pill's width, characters and points")
    func everyLineFits() {
        let tools: [LiveTool] = [
            tool("web_search", ["query": String(repeating: "longword ", count: 12)]),
            tool("read_file", ["path": "/a/" + String(repeating: "x", count: 40) + ".md"]),
            tool("read_file", ["path": "/Users/someone/notes/weekly-garden-plan.md"]),
            tool("mcp__icloud_ro__mail_search_messages", ["query": String(repeating: "invoice ", count: 10)]),
            tool("terminal", ["command": "ssh pi 'journalctl --user -u a-very-long-service-name-for-tests --since today'"]),
            tool("search_files", ["pattern": "outlook-mcp-proxy", "path": "/Users/someone/Documents/Tech"]),
            tool("anything", progress: "Indexing 40 of 90 messages in the archive folder for the search"),
        ]
        let font = UIFont.systemFont(ofSize: 12)
        for t in tools {
            let text = line(t) ?? ""
            #expect(text.count <= LiveStatus.pillLimit, "\(text)")
            #expect(!text.hasSuffix("…") && !text.hasSuffix(" for") && !text.hasSuffix(" the"), "\(text)")
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            #expect(width + 2 <= StatusPillPresentation.maxTextWidth, "\(text) is \(width) pt")
        }
    }

    @Test("The bubble shrinks with its text to empty; Reduce Motion snaps")
    func shrinkToEmpty() {
        #expect(StatusPillPresentation.shrinksToEmpty(from: "Reading GOAL.md", to: "", reduceMotion: false))
        #expect(!StatusPillPresentation.shrinksToEmpty(from: "Reading GOAL.md", to: "", reduceMotion: true))
        #expect(!StatusPillPresentation.shrinksToEmpty(from: "", to: "", reduceMotion: false))
        #expect(!StatusPillPresentation.shrinksToEmpty(from: "Reading GOAL.md", to: "Reading PLAN.md", reduceMotion: false))
        // The reference design's 274 pt bubble less 2 x 14 pt padding; the old cap was 196 pt.
        #expect(StatusPillPresentation.maxTextWidth == 246)
    }

    @Test("Calls open in a replay or a transcript tail are rebuilt for a return")
    func returnToChatSources() throws {
        let events: [[String: Any]] = [
            ["type": "message.start", "payload": ["turn_id": "t"]],
            ["type": "tool.start", "payload": ["tool_id": "a", "name": "read_file", "args": ["path": "/x/notes.md"]]],
            ["type": "tool.complete", "payload": ["tool_id": "a", "name": "read_file"]],
            ["type": "tool.start", "payload": ["tool_id": "w", "name": "declare_work_intent", "args": ["phase": "Checking"]]],
            ["type": "tool.start", "payload": ["tool_id": "b", "name": "terminal", "args": ["command": "cd ~/app && git status"]]],
        ]
        let open = HermesChat.openTools(in: events)
        #expect(open.map(\.id) == ["b"])
        #expect(LiveStatus.pillOperation(for: try #require(open.first))?.text == "Checking repository status")
        let rows: [[String: Any]] = [
            ["role": "user", "content": "find my backup notes"],
            ["role": "assistant", "tool_calls": [["id": "c1", "function": [
                "name": "tool_call",
                "arguments": "{\"calls\":[{\"name\":\"session_search\",\"arguments\":{\"query\":\"backup plan\"}}]}",
            ]]]],
        ]
        let tail = HermesChat.unansweredTools(in: rows)
        #expect(LiveStatus.pillOperation(for: try #require(tail.first))?.text == "Searching past chats for backup plan")
    }
}

@Suite("Activity pill: through the chat handlers")
@MainActor
struct ActivityPillChatTests {
    private func start(_ h: ChatHarness, _ id: String, _ name: String, _ args: [String: Any]) {
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": id, "tool_call_id": id, "name": name, "args": args]])
    }

    private func complete(_ h: ChatHarness, _ id: String, _ name: String) {
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": id, "tool_call_id": id, "name": name,
                                                                 "is_error": false, "result": "{\"exit_code\":0}"]])
    }

    private func openRequests(_ h: ChatHarness) {
        h.presence.openRequests = h.messages.compactMap { message in
            message.request.flatMap { $0.resolved == nil ? OpenRequest(messageID: message.id, request: $0, text: message.text) : nil }
        }
    }

    @Test("The pause between calls keeps a specific line instead of dropping to Thinking")
    func pauseKeepsASpecificLine() async throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        start(h, "r1", "read_file", ["path": "/Users/someone/notes/GOAL.md"])
        #expect(h.chat.currentStatusLine() == "Reading GOAL.md")
        #expect(h.presence.liveStep == "Reading GOAL.md")
        complete(h, "r1", "read_file")
        #expect(h.chat.currentStatusLine() == "Reading GOAL.md")
        var generic = false
        for _ in 0..<60 {
            if h.presence.liveStep == nil || h.presence.liveStep == "Thinking" { generic = true }
            if h.presence.liveStep == "Reading GOAL.md" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!generic)
        #expect(h.presence.liveStep == "Reading GOAL.md")
        // The reply's words replace the pause line.
        h.chat.handleEvent(["type": "message.delta", "payload": ["text": "Here is what I found."]])
        #expect(h.chat.currentStatusLine() == LiveStatus.responding)
    }

    @Test("A stock plan word never names the running operation")
    func objectiveDoesNotOutrankTheOperation() throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        let id = try #require(h.presence.activities.first?.id)
        h.presence.updateWork(id) { work in
            work.reduce(.planUpdated([.init(content: "Review recent test coverage", status: "in_progress")]), sequence: 1)
        }
        start(h, "s1", "web_search", ["query": "Copilot Pro trial"])
        #expect(h.chat.currentStatusLine() == "Looking up Copilot Pro trial")
        complete(h, "s1", "web_search")
        start(h, "e1", "terminal", ["command": "echo checking"])
        #expect(h.chat.currentStatusLine() != "Reviewing tests")
    }

    @Test("The agent's phase wins while current; a newer named call, an approval and the gap are handled")
    func agentPhase() async throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        let id = try #require(h.presence.activities.first?.id)
        h.presence.updateWork(id) { $0.hostPhase = "Checking build status" }
        // Declared in the same batch as this call: the phase names it.
        start(h, "b1", "terminal", ["command": "xcodebuild -scheme App build"])
        #expect(h.chat.currentStatusLine() == "Checking build status")
        complete(h, "b1", "terminal")
        // In the pause the phase stands, not "Thinking".
        #expect(h.chat.currentStatusLine() == "Checking build status")
        // A clearly named call well after the phase is newer work.
        start(h, "g1", "read_file", ["path": "/Users/someone/app/Makefile"])
        #expect(h.chat.currentStatusLine() == "Checking build status")
        complete(h, "g1", "read_file")
        // Left unrefreshed for too long, it gives way to a clearly named call.
        h.chat.phaseStaleAfter = 0.2
        try await Task.sleep(for: .milliseconds(500))
        start(h, "r1", "read_file", ["path": "/Users/someone/app/Package.swift"])
        #expect(h.chat.currentStatusLine() == "Reading Package.swift")
        complete(h, "r1", "read_file")
        // A call that names nothing does not replace the agent's words.
        start(h, "e1", "terminal", ["command": "echo ok"])
        #expect(h.chat.currentStatusLine() == "Checking build status")
        // Waiting for him outranks the phase at once.
        _ = h.ask()
        openRequests(h)
        #expect(h.chat.currentStatusLine() == "Waiting for your answer")
        // The next frame publishes it without waiting behind the dwell.
        complete(h, "e1", "terminal")
        #expect(h.presence.liveStep == "Waiting for your answer")
    }

    @Test("Calls issued together get one line; the next piece of work gets its own")
    func batchKeepsOneLine() async throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        start(h, "p1", "read_file", ["path": "/srv/app/Package.swift"])
        start(h, "p2", "read_file", ["path": "/srv/app/Makefile"])
        start(h, "p3", "web_search", ["query": "Swift concurrency"])
        #expect(h.chat.currentStatusLine() == "Reading Package.swift")
        complete(h, "p2", "read_file")
        #expect(h.chat.currentStatusLine() == "Reading Package.swift")
        // The leading call is done while another runs: the line follows it.
        complete(h, "p1", "read_file")
        #expect(h.chat.currentStatusLine() == "Looking up Swift concurrency")
        complete(h, "p3", "web_search")
        start(h, "n1", "read_file", ["path": "/srv/app/README.md"])
        #expect(h.chat.currentStatusLine() == "Reading README.md")
        // Started later than the batch window: newer work, so its own line.
        try await Task.sleep(for: .milliseconds(Int((HermesChat.batchWindow + 0.2) * 1000)))
        start(h, "n2", "read_file", ["path": "/srv/app/LICENSE.md"])
        #expect(h.chat.currentStatusLine() == "Reading LICENSE.md")
    }

    @Test("The host's conversation title names work whose request states no goal, once")
    func hostTitleNamesGoalLessWork() async throws {
        func title(_ prompt: String, _ pushed: [String]) async throws -> String {
            let h = ChatHarness()
            h.gateway.canonical = true
            h.chat.runtimeID = "rt"; h.chat.storedKey = "rt"; h.chat.shownID = "conversation-title"
            h.chat.attachForSubmissionTest()
            h.gateway.reply = ["admission_id": "adm-1", "status": "queued", "sequence": 1]
            _ = await h.chat.submit(text: prompt, attachments: [])
            for t in pushed { h.chat.handleEvent(["type": "session.title", "session_id": "rt", "payload": ["session_id": "rt", "title": t]]) }
            return CocoCopy.displayTitle(try #require(h.presence.activities.first?.work))
        }
        let named = try await title("it's still doing it", ["Fix game not launching"])
        #expect(named == "Fix game not launching")
        #expect(GoalTitle.fromRequest("fix my game not launching") == "Fix game not launching")
        #expect(GoalTitle.weakens("Find deleted file", from: "Restore deleted file"))
        #expect(!GoalTitle.weakens("Repair photo library", from: "Fix photos"))
        #expect(!GoalTitle.weakens("Compare phone plans", from: "Find phone plans"))
        // Pushed during a turn that did no work, it still names the next one.
        let store = PresenceStore()
        store.noteConversationTitle("Fix game not launching", conversation: "c")
        let id = store.newActivityWork(conversation: "c", prompt: "And here is the kernel log", submission: "s", legacy: false)
        #expect(CocoCopy.displayTitle(try #require(store.activity(id)?.work)) == "Fix game not launching")
        let attached = store.newActivityWork(conversation: "c", prompt: "@file:.hermes/pastes/a.txt\n\nAnd kernel log:", submission: "s3", legacy: false)
        #expect(CocoCopy.displayTitle(try #require(store.activity(attached)?.work)) == "Fix game not launching")
        let other = store.newActivityWork(conversation: "d", prompt: "And here is the kernel log", submission: "s2", legacy: false)
        #expect(CocoCopy.displayTitle(try #require(store.activity(other)?.work)) == CocoCopy.pendingTitle)
        // A name that states no goal is not a title, and a request's own goal wins.
        #expect(try await title("it's still doing it", ["Game trouble"]) == CocoCopy.pendingTitle)
        let own = try await title("Check the backup", ["Fix game not launching"])
        #expect(own == "Check the backup")
    }

    @Test("A bridged work-intent declaration never shows as a connected app")
    func bridgedDeclarationIsHidden() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        start(h, "w0", "tool_call", ["calls": [["name": "declare_work_intent",
                                                 "arguments": ["title": "Fix the build", "phase": "Checking build"]]]])
        #expect(h.chat.currentStatusLine() == "Thinking")
        #expect(h.presence.liveStep != "Using a connected app")
        complete(h, "w0", "tool_call")
        #expect(h.chat.currentStatusLine() == "Thinking")
    }

    private func canonicalTurn(_ h: ChatHarness) async {
        h.gateway.canonical = true
        h.chat.runtimeID = "rt"
        h.chat.storedKey = "rt"
        h.chat.shownID = "conversation-pill"
        h.chat.attachForSubmissionTest()
        h.gateway.reply = ["admission_id": "adm-1", "status": "queued", "sequence": 1]
        _ = await h.chat.submit(text: "Check the backup", attachments: [])
        h.chat.handleEvent(frame(2, "message.start", ["turn_id": "turn-1"]))
        h.chat.handleEvent(frame(3, "session.info", ["running": true, "authority_epoch": 1, "execution_generation": 1]))
        h.chat.handleEvent(frame(4, "tool.start", ["tool_id": "m1", "tool_call_id": "m1", "name": "terminal",
                                                    "args": ["command": "du -sh ~/Downloads"]]))
    }

    private func frame(_ seq: Int, _ type: String, _ payload: [String: Any]) -> [String: Any] {
        ["type": type, "session_id": "rt", "payload": payload, "authority_epoch": 1, "execution_generation": 1,
         "admission_id": "adm-1", "replay_epoch": "replay", "seq": seq]
    }

    @Test("A mid-turn running:false does not idle a turn that carries on")
    func midTurnNotRunningKeepsWorking() async throws {
        let h = ChatHarness()
        await canonicalTurn(h)
        #expect(h.presence.liveStep == "Checking disk usage")
        h.chat.handleEvent(frame(5, "session.info", ["running": false, "authority_epoch": 1, "execution_generation": 1]))
        #expect(h.presence.liveStep != nil)
        try await Task.sleep(for: .seconds(1))
        h.chat.handleEvent(frame(6, "tool.complete", ["tool_id": "m1", "tool_call_id": "m1", "name": "terminal",
                                                       "is_error": false, "result": "{\"exit_code\":0}"]))
        try await Task.sleep(for: .seconds(HermesChat.endConfirmGrace + 1))
        #expect(h.presence.liveStep != nil)
    }

    @Test("A running:false with the message.complete lost never leaves the pill working")
    func lostCompletionDoesNotStick() async throws {
        let h = ChatHarness()
        await canonicalTurn(h)
        h.chat.handleEvent(frame(5, "tool.complete", ["tool_id": "m1", "tool_call_id": "m1", "name": "terminal",
                                                       "is_error": false, "result": "{\"exit_code\":0}"]))
        h.chat.handleEvent(frame(6, "message.delta", ["text": "About 12 GB."]))
        h.chat.handleEvent(frame(7, "session.info", ["running": false, "authority_epoch": 1, "execution_generation": 1]))
        var cleared = false
        for _ in 0..<Int((HermesChat.endConfirmGrace + 5) * 10) {
            if h.presence.liveStep == nil { cleared = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(cleared)
    }
}
