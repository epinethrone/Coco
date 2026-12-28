import Foundation
import Testing
@testable import Hermes

/// Short-form Activity copy: goal titles, one-line results, the short
/// paragraph, step headlines and findings, the outcome badge, eligibility
/// and grouping, and coco-work-intent wire contract 2. Every request and
/// frame here is invented; frame shapes follow the disposable-host capture
/// of 27 Dec 2026 (Hermes v1.1.1). No model is called.
@MainActor
@Suite(.serialized)
struct ActivityCopyTests {
    // MARK: Helpers

    func op(_ name: String, _ args: [String: Any]) -> ActivityWork.Operation { ActivityWork.operation(name: name, args: args) }

    func entry(_ work: ActivityWork) -> ProfileActivity {
        var entry = ProfileActivity(kind: .task, title: "", summary: "", complete: false, conversation: "srv|default|c")
        work.project(&entry)
        entry.work = work
        return entry
    }

    /// A record built through the real reducer. `results` are tool result
    /// payloads; `failed` marks is_error.
    func record(_ prompt: String, _ calls: [(String, String, [String: Any], [String: Any], Bool)],
                ending: ActivityWork.Phase? = .complete, reply: String? = nil) -> ActivityWork {
        var work = ActivityWork(submission: "s", intent: ActivityWork.intentTitle(prompt))
        work.objective = ActivityWork.objective(prompt)
        work.reduce(.start, sequence: 1)
        var sequence = 2
        for (id, name, args, payload, failed) in calls {
            let operation = op(name, args)
            work.reduce(.callStarted(id, operation.label, operation: operation), sequence: sequence)
            work.reduce(.callFinished(id, operation.label, .decode(payload.merging(["name": name, "is_error": failed]) { $1 }), wire: true,
                                      operation: operation), sequence: sequence + 1)
            sequence += 2
        }
        if let reply { work.reportedResult = reply }
        if let ending { work.reduce(.ending(ending, userRow: nil), sequence: sequence) }
        return work
    }

    func frame(_ type: String, _ seq: Int, _ payload: [String: Any], generation: Int = 1, admission: String = "a1") -> [String: Any] {
        ["type": type, "seq": seq, "session_id": "s", "payload": payload, "replay_epoch": "e",
         "authority_epoch": 7, "execution_generation": generation, "admission_id": admission]
    }

    func pluginIntent(_ stage: String, title: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        var payload: [String: Any] = ["work_id": "agent-turn-1", "title": title, "plan": [], "plan_revision": 1,
                                      "source": "plugin.work_intent", "contract": 2, "stage": stage,
                                      "agent_turn_id": "local-1:local-1:ab12cd34"]
        payload.merge(extra) { $1 }
        return payload
    }

    /// A store with one submitted turn bound to execution 7/1/a1.
    func store(prompt: String? = nil, conversation: String = "work") -> (PresenceStore, UUID) {
        let presence = PresenceStore(persistHistory: false)
        let id = presence.newActivityWork(conversation: conversation, prompt: prompt ?? "", submission: nil, legacy: false)
        presence.updateWork(id) { work in
            work.execution = .init(authority: 7, generation: 1, admission: "a1")
            if let prompt {
                work.intent = ActivityWork.intentTitle(prompt)
                work.objective = ActivityWork.objective(prompt)
                if let goal = GoalTitle.fromRequest(prompt) { work.taskTitle = goal; work.titleOrigin = .clientDerived }
            }
            work.reduce(.start, sequence: 1)
        }
        return (presence, id)
    }

    func apply(_ presence: PresenceStore, _ event: [String: Any], conversation: String = "work") {
        presence.applyActivity(event, conversation: conversation, session: "s", canonical: true, preferred: nil)
    }

    static let rawPatterns = [#"(?i)exit(ed)? (with )?code"#, #"\b\d+ ?ms\b"#, #"(?i)structured output"#, #"(?i)not kept"#,
                              #"(?i)search returned"#, #"(?i)printed \d+ lines?"#, #"(?i)\d+ bytes"#, #"^\s*\{"#]

    func isClean(_ text: String) -> Bool {
        !Self.rawPatterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    // MARK: - Contract 2 parsing and matching

    @Test func contract2FieldsParseAndAgentTurnIDIsNeverAMatchKey() throws {
        let parsed = try #require(ActivityWork.parseHostIntent(pluginIntent("ended", title: "Find missing build log", [
            "outcome": "failed", "result": "Could not find the build log.", "summary": "I looked for build.log, but it is not there.",
            "tools_used": 1, "tools_failed": 1, "turn_status": "replied",
        ])))
        #expect(parsed.contract == 2 && parsed.stage == "ended")
        #expect(parsed.turnID == nil, "agent_turn_id must not become the matching turn id")
        #expect(parsed.agentTurnID == "local-1:local-1:ab12cd34")
        #expect(parsed.outcome == "failed")
        #expect(parsed.result == "Could not find the build log")
        #expect(parsed.summary == "I looked for build.log, but it is not there.")
        #expect(parsed.toolsUsed == 1 && parsed.toolsFailed == 1 && !parsed.chatOnly)
        // Contract 1 frames still parse as before.
        let legacy = try #require(ActivityWork.parseHostIntent(["title": "Review notes", "turn_id": "t-9", "plan": []]))
        #expect(legacy.turnID == "t-9" && legacy.contract == nil && legacy.result == nil)
    }

    @Test func agentWordsAreRedactedOrRejectedWhole() throws {
        let leaky = try #require(ActivityWork.parseHostIntent(pluginIntent("ended", title: "Send the report", [
            "result": "Sent the report to sam@example.com", "summary": "I uploaded it to https://example.com/secret?token=abc and emailed it.",
        ])))
        #expect(leaky.result?.contains("@") != true)
        #expect(leaky.summary?.contains("token") != true && leaky.summary?.contains("https") != true)
        let long = String(repeating: "Checked a very long list of things ", count: 6)
        #expect(ActivityWork.parseHostIntent(pluginIntent("ended", title: "Check things", ["result": long]))?.result == nil,
                "an over-long result is rejected, never cut into a fragment")
        #expect(ActivityWork.parseHostIntent(pluginIntent("ended", title: "Check things", ["result": "Ran `rm -rf /tmp/x`"]))?.result == nil)
    }

    @Test func pluginFramesMatchByEnvelopeExecutionNotTurnID() throws {
        let (presence, id) = store(prompt: nil)
        apply(presence, frame("plugin.coco-work-intent.work.intent", 3,
                              pluginIntent("started", title: "Inspect the notes file", ["phase": "Reading notes"])))
        let work = try #require(presence.activity(id)?.work)
        #expect(work.taskTitle == "Inspect the notes file")
        #expect(work.titleOrigin == .hostIntent)
        #expect(work.hostPhase == "Reading notes")
        // A frame for another execution never lands here.
        apply(presence, frame("plugin.coco-work-intent.work.intent", 4,
                              pluginIntent("started", title: "Something else entirely"), generation: 2, admission: "a2"))
        #expect(presence.activity(id)?.work?.taskTitle == "Inspect the notes file")
    }

    @Test func theAgentTitleIsLockedForTheTurn() throws {
        let (presence, id) = store(prompt: "Read the notes file")
        apply(presence, frame("plugin.coco-work-intent.work.intent", 3, pluginIntent("started", title: "Inspect the notes file")))
        apply(presence, frame("plugin.coco-work-intent.work.intent", 4, pluginIntent("progress", title: "A different title")))
        #expect(presence.activity(id)?.title == "Inspect the notes file")
    }

    @Test func declareWorkIntentIsNeverAStepIncludingInsideToolCall() {
        #expect(op("declare_work_intent", ["title": "X y"]).housekeeping)
        let wrapped = op("tool_call", ["calls": [["name": "declare_work_intent", "arguments": ["title": "Check logs"]]]])
        #expect(wrapped.housekeeping && wrapped.planning)
        let single = op("tool_call", ["name": "declare_work_intent", "arguments": ["phase": "Reading"]])
        #expect(single.housekeeping)
        let mixed = op("tool_call", ["calls": [["name": "declare_work_intent", "arguments": ["title": "Check logs"]],
                                               ["name": "read_file", "arguments": ["path": "/srv/app/notes.txt"]]]])
        #expect(!mixed.housekeeping && mixed.kind == .reading && mixed.label == "Reading notes.txt")
        #expect(ActivityWork.isWorkIntentTool(name: "tool_call", args: ["calls": [["name": "declare_work_intent"]]]))
    }

    @Test func chatOnlyDropsTheEntry() {
        let (presence, id) = store(prompt: "Thanks, that is all")
        apply(presence, frame("tool.start", 2, ["tool_call_id": "c1", "name": "web_search", "args": ["query": "weather"]]))
        apply(presence, frame("plugin.coco-work-intent.work.intent", 3, pluginIntent("ended", title: "Wrap up", ["chat_only": true])))
        #expect(presence.activity(id)?.isActivityEligible == false)
        #expect(!presence.visibleActivities.contains { $0.id == id })
    }

    @Test func agentDoneNeverOverridesAHostStopOrFailure() throws {
        var stopped = record("Clean up the old build folders", [
            ("c1", "terminal", ["command": "ls -d build-*"], ["result": ["output": "build-old", "exit_code": 0]], false),
        ], ending: nil)
        stopped.agentOutcome = "done"
        stopped.agentResult = "Removed the old build folders"
        stopped.reduce(.ending(.interrupted, userRow: nil), sequence: 50)
        let shownStop = entry(stopped).presentation
        #expect(shownStop.badge.label == "Stopped")
        #expect(shownStop.result.hasPrefix("Stopped"))
        #expect(!shownStop.result.contains("Removed"))
        #expect(!shownStop.result.lowercased().contains("failed"), "a stop is Stopped, not Failed")

        var failed = stopped
        failed.phase = .running
        failed.phaseSequence = nil
        failed.reduce(.ending(.failed, userRow: nil), sequence: 60)
        let shownFail = entry(failed).presentation
        #expect(shownFail.badge == ActivityOutcomeBadge(label: "Failed", tone: .failure))
        #expect(!shownFail.result.contains("Removed"))
    }

    @Test func successWithAFailedStepIsAlwaysQualified() {
        var work = record("Clean up the old build folders", [
            ("c1", "terminal", ["command": "ls -d build-*"], ["result": ["output": "build-old\nbuild-tmp", "exit_code": 0]], false),
            ("c2", "terminal", ["command": "rm -r build-old"], ["result": ["output": "rm: build-old: Permission denied", "exit_code": 1]], true),
        ])
        work.agentOutcome = "done"
        work.agentResult = "Removed the build folders"
        let item = entry(work)
        let shown = item.presentation
        #expect(shown.badge == ActivityOutcomeBadge(label: "Completed with errors", tone: .partial))
        #expect(item.outcomeBadge == shown.badge)
        #expect(shown.result.contains("failed"))
        #expect(!shown.result.contains("1 step"))
        #expect(shown.paragraph.lowercased().contains("failed"))
        let failedStep = item.steps.first { $0.state == .failed }
        #expect(failedStep?.headline == "Deleting files failed")
        #expect(failedStep?.finding == "Permission denied")
    }

    @Test func agentAdmittedFailureShowsFailedWithItsOwnWords() {
        var work = record("Find last night's deploy log", [
            ("f1", "terminal", ["command": "ls deploy.log"], ["result": ["output": "ls: deploy.log: No such file or directory", "exit_code": 1]], true),
        ])
        work.agentOutcome = "failed"
        work.agentResult = "Could not find last night's deploy log"
        let shown = entry(work).presentation
        #expect(shown.badge.label == "Failed")
        #expect(shown.result == "Could not find last night's deploy log")
    }

    @Test func agentResultAndSummaryAreTheRowLineAndParagraph() {
        var work = record("Compare the battery range of the e-bikes on my list", [
            ("w1", "web_search", ["query": "e-bike range"], ["result": ["results": []]], false),
        ])
        work.agentResult = "Compared battery range across three e-bikes"
        work.agentSummary = "I checked two reviews. The second bike has the longest range."
        let shown = entry(work).presentation
        #expect(shown.result == "Compared battery range across three e-bikes")
        #expect(shown.paragraph == "I checked two reviews. The second bike has the longest range.")
        #expect(shown.badge.label == "Complete")
    }

    // MARK: - Goal titles

    @Test func goalTitlesAreShortImperativesNeverTheMessage() {
        let cases: [(String, String?)] = [
            ("what architecture is this mac?", "Check Mac architecture"),
            ("Find free trial offers for AI pro plans", "Find free trial offers"),
            ("OK can you now merge the PRs currently with no change requests and approved?", "Merge PRs"),
            ("Scan my whole home folder for files over 1 GB", "Scan whole home folder for files"),
            ("Start the nightly backup in the background and keep an eye on it", "Start nightly backup in background"),
            ("Have an assistant compare the three router models I shortlisted and summarise the differences", "Compare three router models"),
            ("never mind, just check Downloads", "Check Downloads"),
            ("Can you check if there are any other MCPs on the pi needing to be updated? Like Slack?", "Check for MCPs on Pi"),
            ("What is. my ps4 ip?", "Find PS4 IP"),
            ("What's the difference between TCP and UDP, in two sentences?", "Compare TCP and UDP"),
            ("the issue persists", nil),
            ("Possibly something related to the scheduler", nil),
            ("Is my mac arm64 or x64?", nil),
            ("Mhm", nil),
            ("[IMPORTANT: Background process proc_1 completed normally (exit code 0).", nil),
        ]
        for (prompt, expected) in cases {
            #expect(GoalTitle.fromRequest(prompt) == expected, "\(prompt)")
        }
        #expect(GoalTitle.fromRequest("I deleted notes/plan.md by accident yesterday, can you get it back?")?.hasPrefix("Restore") == true)
        #expect(GoalTitle.fromRequest("The cleanup job deleted a file off my pi by mistake. Can you bring it back and put it in Downloads")
                == "Restore deleted file from Pi")
    }

    @Test func noTitleEverEndsOnADanglingWordOrCopiesALongMessage() {
        let prompts = [
            "Please look into why the sync job keeps failing on the staging server and fix it if you can",
            "Can you go through all of my open pull requests and tell me which ones are ready for review",
            "Help me plan my week. Ask about my priorities and available time, then propose a schedule.",
            "Search online for weather conditions in Montreal Canada",
            "Read notes.txt in the working directory, then run a quick shell check.",
        ]
        for prompt in prompts {
            guard let title = GoalTitle.fromRequest(prompt) else { continue }
            let words = GoalTitle.words(title)
            #expect((2...7).contains(words.count), "\(title)")
            #expect(!GoalTitle.dangling.contains(GoalTitle.bare(words.last!)), "\(title)")
            #expect(title.lowercased() != prompt.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".?")), "\(title)")
            #expect(GoalTitle.accept(title, request: prompt) == title)
        }
        #expect(GoalTitle.accept("Sidebar layout investigation", request: nil) == nil, "not imperative")
        #expect(GoalTitle.accept("Check the", request: nil) == nil, "dangling")
        #expect(GoalTitle.accept("Why is it broken", request: nil) == nil)
    }

    @Test func aFollowUpIsTitledByItsConversationsEarlierWork() {
        let presence = PresenceStore(persistHistory: false)
        let first = presence.newActivityWork(conversation: "pi", prompt: "Restore the deleted backup file from the server", submission: nil, legacy: false)
        presence.updateWork(first) { work in
            let read = ActivityWork.operation(name: "search_files", args: ["pattern": "backup"])
            work.reduce(.start, sequence: 1)
            work.reduce(.callStarted("s1", read.label, operation: read), sequence: 2)
            work.reduce(.ending(.interrupted, userRow: nil), sequence: 3)
        }
        let firstTitle = presence.activity(first)?.title
        #expect(firstTitle == "Restore deleted backup file from server")
        let follow = presence.newActivityWork(conversation: "pi", prompt: "Possibly something related to the scheduler", submission: nil, legacy: false)
        #expect(presence.activity(follow)?.title == firstTitle)
        // Another conversation's work is never context.
        let other = presence.newActivityWork(conversation: "elsewhere", prompt: "the issue persists", submission: nil, legacy: false)
        #expect(presence.activity(other)?.title == CocoCopy.pendingTitle)
    }

    @Test func noToolNameTitleWhileTheRequestMayStillArrive() {
        // A run started on Desktop: no prompt yet, a tool already running.
        var work = ActivityWork(submission: nil, intent: nil)
        work.reduce(.start, sequence: 1)
        let probe = op("terminal", ["command": "uname -m"])
        work.reduce(.callStarted("t1", probe.label, operation: probe), sequence: 2)
        let open = entry(work)
        #expect(open.title == CocoCopy.pendingTitle)
        #expect(open.presentation.titlePending)
        // The request loads: a goal replaces the placeholder (not a title).
        work.intent = ActivityWork.intentTitle("what architecture is this mac?")
        work.objective = ActivityWork.objective("what architecture is this mac?")
        #expect(entry(work).title == "Check Mac architecture")
        #expect(!entry(work).presentation.titlePending)
    }

    @Test func aSettledRecordWithoutAGoalIsNamedFromItsWorkNeverRunProgram() {
        let work = record("the issue persists", [
            ("t1", "terminal", ["command": "du -sh ~/Library/Caches"], ["result": ["output": "2G", "exit_code": 0]], false),
            ("e1", "patch", ["path": "/srv/app/config.yaml"], ["result": ["success": true, "files_modified": ["config.yaml"]]], false),
        ])
        let title = entry(work).title
        #expect(title == "Update config.yaml")
        #expect(!title.hasPrefix("Run "))
    }

    @Test func aTitleIsPublishedOnceAndKept() throws {
        let (presence, id) = store(prompt: "what architecture is this mac?")
        apply(presence, frame("tool.start", 2, ["tool_call_id": "t1", "name": "web_search", "args": ["query": "mac chips"]]))
        let shown = try #require(presence.activity(id)?.work?.titleShownAt)
        #expect(presence.activity(id)?.title == "Check Mac architecture")
        // An agent title does not replace a goal once the goal has been shown:
        // that was the late churn in 05AD.
        presence.updateWork(id) { work in
            work.applyHostIntent(.init(workID: "w", turnID: nil, title: "Identify the Mac chip", plan: nil, planRevision: nil,
                                       phase: nil, source: nil), now: shown.addingTimeInterval(1))
        }
        #expect(presence.activity(id)?.title == "Check Mac architecture")
        // Before anything is shown, a declared goal can still set the title.
        let fresh = store(prompt: nil)
        let freshID = try #require(fresh.1)
        fresh.0.updateWork(freshID) { work in
            work.applyHostIntent(.init(workID: "w", turnID: nil, title: "Identify the Mac chip", plan: nil,
                                       planRevision: nil, phase: nil, source: nil))
        }
        #expect(fresh.0.activity(freshID)?.title == "Identify the Mac chip")
        // An agent title that arrives after the work has ended is a churn,
        // not a correction.
        presence.updateWork(id) { work in
            work.reduce(.ending(.complete, userRow: nil), sequence: 90)
            work.applyHostIntent(.init(workID: "w2", turnID: nil, title: "Identify the Mac chip", plan: nil,
                                       planRevision: nil, phase: nil, source: nil))
        }
        #expect(presence.activity(id)?.title == "Check Mac architecture")
        // While it is still open, a later declared goal is allowed.
        let open = store(prompt: "what architecture is this mac?")
        let openPresence = open.0
        let openID = try #require(open.1)
        openPresence.updateWork(openID) { work in
            work.applyHostIntent(.init(workID: "w2", turnID: nil, title: "Identify the Mac chip", plan: nil,
                                       planRevision: nil, phase: nil, source: nil))
        }
        #expect(openPresence.activity(openID)?.title == "Identify the Mac chip")
        // ...but never replaces a title once it is the agent's, nor a title
        // shown for longer than the grace.
        let (later, laterID) = store(prompt: "what architecture is this mac?")
        apply(later, frame("tool.start", 2, ["tool_call_id": "t1", "name": "web_search", "args": ["query": "mac chips"]]))
        let laterShown = try #require(later.activity(laterID)?.work?.titleShownAt)
        later.updateWork(laterID) { work in
            work.applyHostIntent(.init(workID: "w", turnID: nil, title: "Identify the Mac chip", plan: nil, planRevision: nil,
                                       phase: nil, source: nil), now: laterShown.addingTimeInterval(10))
        }
        #expect(later.activity(laterID)?.title == "Check Mac architecture")
    }

    /// Always proposes the same better title, for the watched-title rule.
    @MainActor final class TitleWriter: WorkNarrationWriter {
        var asked = 0
        func write(_ request: WorkNarration.Request) async -> String? { nil }
        func writeActivity(_ brief: SemanticBrief) async -> SemanticDraft? {
            asked += 1
            return brief.wantsTitle ? SemanticDraft(title: "Investigate sidebar layout jump") : nil
        }
    }

    @Test func aTitleOnScreenIsNeverRewrittenButAnUnseenOneMayImprove() async throws {
        for watched in [true, false] {
            let writer = TitleWriter()
            let presence = PresenceStore(persistHistory: false)
            ActivityNarrationRuntime.installIfNeeded(for: presence, writer: writer, refinementInterval: .zero)
            defer { ActivityNarrationRuntime.remove(for: presence) }
            let engine = try #require(ActivityNarrationRuntime.engine(for: presence))
            engine.historyVisible = watched
            let id = presence.newActivityWork(conversation: "srv|default|watched-\(watched)", prompt: "Check the sidebar layout",
                                              submission: "w-\(watched)", legacy: false)
            let read = ActivityWork.operation(name: "read_file", args: ["path": "SidebarLayout.swift"])
            presence.updateWork(id) { work in
                work.reduce(.start)
                work.reduce(.callStarted("r1", read.label, operation: read))
            }
            for _ in 0..<60 where presence.activity(id)?.title != "Investigate sidebar layout jump" {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(presence.activity(id)?.title == (watched ? "Check the sidebar layout" : "Investigate sidebar layout jump"))
        }
    }

    @Test func aRefusedLateTitleStillDeliversTheAgentsResult() throws {
        let (presence, id) = store(prompt: "what architecture is this mac?")
        apply(presence, frame("tool.start", 2, ["tool_call_id": "t1", "name": "web_search", "args": ["query": "mac chips"]]))
        #expect(presence.activity(id)?.work?.titleShownAt != nil)
        apply(presence, frame("plugin.coco-work-intent.work.intent", 3,
                              pluginIntent("ended", title: "Identify the Mac chip",
                                           ["outcome": "done", "result": "Found that this Mac is arm64.", "phase": "Checking chip",
                                            "summary": "I checked the chip. It is arm64."])))
        let work = try #require(presence.activity(id)?.work)
        #expect(presence.activity(id)?.title == "Check Mac architecture")
        #expect(work.agentResult?.contains("arm64") == true)
        #expect(work.agentSummary?.contains("arm64") == true)
        #expect(work.hostPhase == "Checking chip")
    }

    // MARK: - Row result line

    @Test func theLiveLineIsOneCalmPresentTenseLine() {
        var work = ActivityWork(submission: "s", intent: ActivityWork.intentTitle("Check why the build fails"))
        work.objective = ActivityWork.objective("Check why the build fails")
        work.reduce(.start, sequence: 1)
        var lines: Set<String> = [entry(work).presentation.result]
        for (n, (name, args)) in [("terminal", ["command": "xcodebuild -scheme App build"]), ("read_file", ["path": "/p/Package.resolved"]),
                                  ("search_files", ["pattern": "Charts"])].enumerated() {
            let operation = op(name, args)
            work.reduce(.callStarted("c\(n)", operation.label, operation: operation), sequence: 2 + n * 2)
            lines.insert(entry(work).presentation.result)
            work.reduce(.callFinished("c\(n)", operation.label, .decode(["name": name, "is_error": false, "result": ["exit_code": 0]]),
                                      wire: true, operation: operation), sequence: 3 + n * 2)
            lines.insert(entry(work).presentation.result)
        }
        #expect(lines == ["Checking why the build fails"])
        #expect(!lines.contains("Thinking"))
    }

    @Test func settledResultsArePlainPastTenseWithoutCounts() {
        let check = record("what architecture is this mac?", [
            ("t1", "search_files", ["pattern": "arch", "path": "/srv"], ["result": ["matches": [["path": "a.txt"]], "total_count": 41]], false),
        ])
        let line = entry(check).presentation.result
        #expect(line == "Checked Mac architecture")
        #expect(line.range(of: #"\d+ (steps?|matches?)"#, options: .regularExpression) == nil)
        let replied = record("Merge the approved pull requests", [
            ("m1", "terminal", ["command": "gh pr merge 12 --squash"], ["result": ["output": "Merged", "exit_code": 0]], false),
        ], reply: "I merged #12. Nothing else was approved.")
        #expect(entry(replied).presentation.result == "Merged #12")
        let fallback = record("Merge the approved pull requests", [
            ("m1", "terminal", ["command": "gh pr merge 12 --squash"], ["result": ["output": "Merged", "exit_code": 0]], false),
        ])
        #expect(entry(fallback).presentation.result != "Completed the recorded steps")
        #expect(!entry(fallback).presentation.result.contains("step"))
    }

    @Test func generatedCopyCannotChangeTheResultOrParagraph() {
        var work = record("what architecture is this mac?", [
            ("t1", "web_search", ["query": "mac"], ["result": ["results": []]], false),
        ])
        let before = entry(work).presentation
        var semantic = SemanticActivity(provenance: .init(revision: SemanticRevision.of(work), purpose: .final, execution: nil,
                                                          generatedAt: Date(), usedIntentCues: false))
        semantic.subtitle = "set out to but isn't this making two calls"
        semantic.summary = "A different, generated account."
        work.semantic = semantic
        let after = entry(work).presentation
        #expect(after.result == before.result)
        #expect(after.paragraph == before.paragraph)
    }

    // MARK: - Steps

    @Test func stepFindingsCarryNoRawExecutionMetadata() {
        let work = record("Check the disk and the logs", [
            ("t1", "terminal", ["command": "gh pr list --json number"], ["result": ["output": "[{\"number\": 3}]", "exit_code": 0]], false),
            ("t2", "terminal", ["command": "./scripts/test.sh"], ["result": ["output": "running\n12 passed in 4.1s", "exit_code": 0], "duration_s": 6.5], false),
            ("s1", "search_files", ["pattern": "deleted", "path": "/srv/notes"], ["result": ["matches": [], "total_count": 0]], false),
            ("s2", "search_files", ["pattern": "helper", "path": "/srv/scripts"],
             ["result": ["matches": [["path": "/srv/scripts/launch.sh"], ["path": "/srv/scripts/env.sh"]], "total_count": 2]], false),
            ("r1", "read_file", ["path": "/srv/notes/a.md"], ["result": ["content": "x\ny", "total_lines": 2, "file_size": 3]], false),
            ("u1", "terminal", ["command": "uname -m"], ["result": ["output": "arm64", "exit_code": 0]], false),
            ("x1", "terminal", ["command": "xcodebuild -scheme App build"], ["result": ["output": "error: Missing package product 'Charts'", "exit_code": 65]], true),
        ])
        let steps = entry(work).steps
        for step in steps {
            #expect(isClean(step.headline ?? ""), "\(step.headline ?? "")")
            #expect(isClean(step.finding ?? ""), "\(step.finding ?? "")")
            let detail = work.stepDetail(step.id)
            #expect(detail.map { isClean($0.explanation) } == true, "\(detail?.explanation ?? "")")
            #expect(detail?.findings.allSatisfy(isClean) == true)
            #expect(detail?.explanation.contains("`") == false, "the raw command lives behind the disclosure")
        }
        #expect(steps[0].finding == nil, "structured output: say less")
        #expect(steps[1].finding == "12 passed")
        #expect(steps[2].finding == "No matches found")
        #expect(steps[3].finding == "Found matches in launch.sh and env.sh")
        #expect(steps[4].finding == nil)
        #expect(steps[5].finding == "Returned arm64")
        #expect(steps[6].headline?.hasSuffix(" failed") == true)
        #expect(steps[6].finding == "Missing package product 'Charts'")
        #expect(work.stepDetail(steps[1].id)?.command == "./scripts/test.sh")
    }

    /// Lines real sessions put under a step before this existed.
    @Test func findingsAreNeverProgramOutput() {
        for raw in ["169\tMERGED\t2026-01-02T19:54:34Z", "+ log.warning(\"Could not save %s\", q.id, type(e).__name__)",
                    "Job state = running", "Bench\tcompleted\tsuccess", "## 169 1465 passed, 13 warnings in 96.16s"] {
            let work = record("Check the merge status", [("t1", "terminal", ["command": "./status.sh"], ["result": ["output": "a b c\n" + raw, "exit_code": 0]], false)])
            #expect(entry(work).steps[0].finding == nil, "\(raw)")
        }
    }

    @Test func aCommandStepIsNamedLikeThePillButClaimsNoOutcome() {
        let work = record("Look at the services", [
            ("t1", "terminal", ["command": "cd /srv && launchctl list | grep sync"], ["result": ["output": "x", "exit_code": 0]], false),
            ("t2", "terminal", ["command": "cd /srv/app && git merge feature && echo done"], ["result": ["output": "done", "exit_code": 0]], false),
        ])
        let steps = entry(work).steps
        #expect(steps[0].headline != "Ran a command", "\(steps[0].headline ?? "")")
        #expect(steps[1].headline?.hasPrefix("Merged") != true)
    }

    @Test func aLookupIsTheResultWhenNothingElseIs() {
        var work = record("the issue persists", [("s1", "web_search", ["query": "launch error codes"], ["result": ["results": 3]], false)])
        work.contextTitle = "Fix game not launching"
        #expect(CocoCopy.resultLine(entry(work), work: work) == "Looked up launch error codes")
    }

    @Test func theReplysAnswerIsTheResult() {
        let cases: [(String, String?)] = [
            ("I couldn't recover the deleted file itself, but here's a fresh copy of what I think it was: a tool for the console, downloaded again.", "Couldn't recover the deleted file itself"),
            ("Your server is at **10.0.0.4**.\n\nI just checked: it's on.", "Your server is at 10.0.0.4"),
            ("Checked the server. The gateway is running three upstreams: a, b and c.", "Checked the server; The gateway is running three upstreams"),
            ("The kernel log shows the failure, and it happens before the game's own code runs.", "The kernel log shows the failure"),
            ("The backup stopped because its token expired.", "The backup stopped because its token expired"),
            ("Fixed the login test by changing `LOGIN_TIMEOUT` in `app/config.py` from 3 to 30 seconds; the full suite now passes (42 tests).", "Fixed the login test by changing LOGIN_TIMEOUT in app/config.py from 3 to 30 seconds"),
            // Bad news is never cut off, and talk is not a result.
            ("Fixed the login page and the redirect on the staging site and the main site today, but the timeout test still fails on both of them.", nil),
            ("Here's what I found for you today.", nil), ("I can't tell.", nil), ("Your files are safe if the disk holds.", nil),
            ("This is the 1.7 build.", nil), ("Would you like me to merge it?", nil), ("Your request will be handled soon.", nil),
        ]
        for (reply, expected) in cases {
            let got = CocoCopy.replyLead(reply)
            #expect(got == expected)
        }
        // The probe that failed is not the news when the answer was found.
        var work = record("What is my server ip?", [
            ("t1", "terminal", ["command": "arp -a"], ["result": ["output": "", "exit_code": 1]], true),
            ("t2", "terminal", ["command": "ping -c 1 10.0.0.4"], ["result": ["output": "ok", "exit_code": 0]], false)])
        work.reportedResult = "Your server is at 10.0.0.4."
        #expect(CocoCopy.resultLine(entry(work), work: work) == "Your server is at 10.0.0.4")
        #expect(work.orderedCalls.first.map(CocoCopy.stepHeadline)?.hasSuffix("failed") == true)
    }

    @Test func aCommandWithNoNameSaysWhatItWorkedWith() {
        let work = record("Sort out the services", [
            ("t1", "terminal", ["command": "launchctl disable gui/501/local.sync && launchctl bootout gui/501/local.sync"], ["result": ["output": "x", "exit_code": 0]], false),
            ("t2", "terminal", ["command": "cd /srv/app; git reset -q --hard; git checkout -q main"], ["result": ["output": "x", "exit_code": 0]], false),
            ("t3", "terminal", ["command": "mystery --now"], ["result": ["output": "x", "exit_code": 0]], false),
            ("t4", "terminal", ["command": "launchctl list"], ["result": ["output": "x", "exit_code": 0]], false)])
        let lines = work.orderedCalls.map(CocoCopy.stepHeadline)
        #expect(lines == ["Worked on background services", "Worked on the repository", "Ran mystery", "Checked a service"])
    }

    @Test func aRecordWithNoGoalInItsRequestIsTitledByItsResult() {
        var work = record("the issue persists", [("e1", "patch", ["path": "/srv/notes/lessons.md"], ["result": ["success": true]], false)])
        work.reportedResult = "I found and disabled the background process that kept relaunching the login. It's stopped now."
        #expect(CocoCopy.displayTitle(work) == "Disable background process")
        work.reportedResult = "All six approved PRs are merged: #1, #2 and #3. All checks pass."
        #expect(CocoCopy.displayTitle(work).hasPrefix("Merge"))
        #expect(CocoCopy.resultLine(entry(work), work: work) == "All six approved PRs are merged")
        for hedge in ["The PRs are merged once you approve them.", "Nothing was changed.", "This is fixed if the test passes."] {
            #expect(CocoCopy.replyLead(hedge) == nil, "\(hedge)")
        }
    }

    @Test func findingsAreNeverAFileNameOrListingRow() {
        let work = record("Check the ssh keys on the server", [
            ("l1", "terminal", ["command": "ls -la ~/.ssh/"], ["result": ["output": "config\nid_ed25519\nid_ed25519.pub", "exit_code": 1]], true),
            ("l2", "terminal", ["command": "ls ~/notes"], ["result": ["output": "a.md\n!WARNING (account).md\nb.md", "exit_code": 0]], false),
        ])
        let steps = entry(work).steps
        #expect(steps[0].finding == "The command reported an error")
        #expect(steps[1].finding == nil)
        #expect(CocoCopy.agentParagraph("**What the log shows**", limit: 320) == nil)
        #expect(CocoCopy.agentParagraph("# History\n| a | b |", limit: 320) == nil)
    }

    // MARK: - Eligibility and grouping

    @Test func aQuestionAnsweredByStatusProbesIsNotAnActivity() {
        let probe = record("Is my mac arm64 or x64?", [
            ("t1", "terminal", ["command": "uname -m; sysctl -n machdep.cpu.brand_string"], ["result": ["output": "arm64", "exit_code": 0]], false),
        ])
        #expect(!probe.eligible)
        let research = record("what's new in AI this week?", [
            ("w1", "web_search", ["query": "AI news"], ["result": ["results": []]], false),
        ])
        #expect(research.eligible, "real research still counts")
        let task = record("Check the disk space on this Mac", [
            ("d1", "terminal", ["command": "df -h"], ["result": ["output": "ok", "exit_code": 0]], false),
        ])
        #expect(task.eligible, "a request phrased as a task still counts")
        let writes = record("is the cache too big?", [
            ("d2", "terminal", ["command": "du -sh ~/Library/Caches > /tmp/size.txt"], ["result": ["output": "", "exit_code": 0]], false),
        ])
        #expect(writes.eligible, "anything that is not a pure read-only probe counts")
        #expect(StepEvidence.isReadOnlyProbe("uname -m | tr a-z A-Z"))
        #expect(!StepEvidence.isReadOnlyProbe("sysctl -w kern.x=1"))
        #expect(!StepEvidence.isReadOnlyProbe("ping -c 1 host…"))
    }

    @Test func aCompletionAfterBackgroundingJoinsItsParent() throws {
        let presence = PresenceStore(persistHistory: false)
        let parent = presence.newActivityWork(conversation: "work", prompt: "Have a helper compare two router models", submission: nil, legacy: false)
        presence.updateWork(parent) { work in
            work.execution = .init(authority: 7, generation: 1, admission: "a1")
            work.reduce(.start, sequence: 1)
        }
        apply(presence, frame("subagent.spawn_requested", 2, ["subagent_id": "sa-1"]))
        apply(presence, frame("message.complete", 3, ["status": "complete"]))
        // The app went to the background: the socket dropped and the child
        // is no longer vouched for.
        presence.disconnectActivityDependents(in: "work")
        #expect(presence.activity(parent)?.work?.children["sa-1"] == .unknown)
        // The host's completion wake arrives later.
        apply(presence, frame("message.start", 10, ["turn_id": "w1", "display_kind": "async_delegation_complete",
                                                     "display_metadata": ["task_count": 1, "failed_count": 0]],
                              generation: 1, admission: "wake"), conversation: "work")
        #expect(presence.activities.filter { $0.conversation == "work" }.count == 1)
        let work = try #require(presence.activity(parent)?.work)
        #expect(work.consumedCompletions == ["sa-1"])
        #expect(work.children["sa-1"] == .completed, "settled by the host card's own failed_count of zero")
    }

    @Test func twoOwnersOfOutstandingWorkNeverBind() {
        let presence = PresenceStore(persistHistory: false)
        for (n, admission) in ["a1", "a2"].enumerated() {
            let id = presence.newActivityWork(conversation: "work", prompt: "Have a helper check branch \(n)", submission: nil, legacy: false)
            presence.updateWork(id) { work in
                work.execution = .init(authority: 7, generation: n + 1, admission: admission)
                work.reduce(.start, sequence: 1)
                work.reduce(.child("sa-\(n)", .unknown))
            }
        }
        #expect(presence.continuationParent(conversation: "work", kind: DelegationCompletion.displayKind) == nil)
    }
}
