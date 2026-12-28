import Foundation
import Testing
@testable import Hermes

/// Follow-up questions about running work, normalized titles and outcome
/// lines, and the per-step detail (what was done, what the result showed).
/// Model answers come from an injected fake writer; nothing here says
/// anything about real model quality.
@MainActor
@Suite(.serialized)
struct ActivityFollowUpAndStepCopyTests {
    func op(_ name: String, _ args: [String: Any]) -> ActivityWork.Operation { ActivityWork.operation(name: name, args: args) }

    func entry(_ work: ActivityWork) -> ProfileActivity {
        var entry = ProfileActivity(kind: .task, title: "", summary: "", complete: false, conversation: "srv|default|c")
        work.project(&entry)
        entry.work = work
        return entry
    }

    /// One settled record built through the real reducer.
    func record(_ prompt: String, _ calls: [(String, String, [String: Any], [String: Any])]) -> ActivityWork {
        var work = ActivityWork(submission: "s", intent: ActivityWork.intentTitle(prompt))
        work.objective = ActivityWork.objective(prompt)
        work.reduce(.start, sequence: 1)
        var sequence = 2
        for (id, name, args, payload) in calls {
            let operation = op(name, args)
            work.reduce(.callStarted(id, operation.label, operation: operation), sequence: sequence)
            work.reduce(.callFinished(id, operation.label, .decode(payload.merging(["name": name, "is_error": false]) { $1 }), wire: true,
                                      operation: operation), sequence: sequence + 1)
            sequence += 2
        }
        work.reduce(.ending(.complete, userRow: nil), sequence: sequence)
        return work
    }

    func waitUntil(_ timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - 1. A question about running work is not its own Activity

    @Test func statusQuestionsAboutBackgroundWorkAreNotActivities() {
        let poll = record("is it still running?", [
            ("p1", "process_manage", ["action": "poll", "session_id": "proc_4dae56ca81f6"], ["result": ["status": "running"]]),
        ])
        #expect(!poll.eligible)
        #expect(!entry(poll).isActivityEligible)

        let log = record("but isn't this making two model calls", [
            ("l1", "process_manage", ["action": "log", "session_id": "proc_4dae"], ["result": ["output": "model call 1\nmodel call 2"]]),
            ("l2", "terminal", ["command": "ps aux | grep train.py"], ["result": ["output": "train.py", "exit_code": 0]]),
            ("l3", "terminal", ["command": "tail -n 50 /tmp/train.log 2>&1"], ["result": ["output": "epoch 3", "exit_code": 0]]),
            ("l4", "read_file", ["path": "/tmp/run/nohup.out"], ["result": ["content": "ok"]]),
        ])
        #expect(!log.eligible, "only status checks of existing work")
        #expect(!entry(log).isActivityEligible)

        // A question that the agent answered with words alone is not one either.
        let words = record("why did it take so long?", [])
        #expect(!entry(words).isActivityEligible)

        // Real work of its own keeps its own entry: stopping the process,
        // or reading project code.
        let kill = record("stop it", [("k1", "process_manage", ["action": "kill", "session_id": "proc_4dae"], ["result": ["success": true]])])
        #expect(kill.eligible)
        let code = record("Explain how the narration engine batches calls", [
            ("c1", "read_file", ["path": "Hermes/WorkNarration.swift"], ["result": ["content": "struct WorkNarration"]]),
        ])
        #expect(code.eligible)
        // A shell line that writes, or runs anything else, is real work.
        #expect(!StepEvidence.statusOnly("ps aux > procs.txt"))
        #expect(!StepEvidence.statusOnly("pkill -f train.py"))
        #expect(StepEvidence.statusOnly("pgrep -fl python; sleep 5"))
    }

    @Test func statusQuestionStaysOutOfTheHistoryThroughTheHostEventPath() throws {
        let presence = PresenceStore(persistHistory: false)
        func event(_ type: String, generation: Int, seq: Int, _ payload: [String: Any] = [:]) -> [String: Any] {
            ["type": type, "session_id": "rt", "authority_epoch": 1, "execution_generation": generation,
             "admission_id": "adm-\(generation)", "seq": seq, "payload": payload]
        }
        // The task: launches a background process.
        let task = try #require(presence.applyActivity(event("message.start", generation: 1, seq: 1), conversation: "c",
                                                       session: "rt", canonical: true, preferred: nil))
        presence.applyActivity(event("tool.start", generation: 1, seq: 2, ["tool_call_id": "t1", "name": "terminal",
                                     "args": ["command": "python train.py", "background": true]]),
                               conversation: "c", session: "rt", canonical: true, preferred: nil)
        presence.applyActivity(event("tool.complete", generation: 1, seq: 3, ["tool_call_id": "t1", "name": "terminal",
                                     "result": ["session_id": "proc_1", "exit_code": 0]]),
                               conversation: "c", session: "rt", canonical: true, preferred: nil)
        presence.applyActivity(event("message.complete", generation: 1, seq: 4, ["status": "complete"]),
                               conversation: "c", session: "rt", canonical: true, preferred: nil)
        // The follow-up question: only polls that process.
        let question = try #require(presence.applyActivity(event("message.start", generation: 2, seq: 5), conversation: "c",
                                                           session: "rt", canonical: true, preferred: nil))
        presence.applyActivity(event("tool.start", generation: 2, seq: 6, ["tool_call_id": "q1", "name": "process_manage",
                                     "args": ["action": "poll", "session_id": "proc_1"]]),
                               conversation: "c", session: "rt", canonical: true, preferred: nil)
        presence.applyActivity(event("tool.complete", generation: 2, seq: 7, ["tool_call_id": "q1", "name": "process_manage",
                                     "result": ["status": "running"]]),
                               conversation: "c", session: "rt", canonical: true, preferred: nil)
        presence.applyActivity(event("message.complete", generation: 2, seq: 8, ["status": "complete"]),
                               conversation: "c", session: "rt", canonical: true, preferred: nil)
        #expect(task != question)
        #expect(presence.activity(task)?.isActivityEligible == true)
        #expect(presence.activity(question)?.isActivityEligible == false)
    }

    // MARK: - 2. Titles are normalized task names, never the person's words

    @Test func questionsAndRemarksNeverBecomeTitles() {
        for prose in ["but isn't this making two model calls", "is the backup still running?", "so what happened there",
                      "Why is the build red?", "and can you also check the logs", "ok cool"] {
            #expect(WorkNarration.deterministicTitle(intent: prose, plan: nil) == nil, "\(prose)")
            #expect(WorkNarration.isConversational(prose), "\(prose)")
        }
        // Lead-ins are removed and the task kept.
        #expect(WorkNarration.deterministicTitle(intent: "Can you pause all routines?", plan: nil) == "Pause all routines")
        #expect(WorkNarration.deterministicTitle(intent: "Please send an email to Sam", plan: nil) == "Send an email to Sam")
        #expect(WorkNarration.deterministicTitle(intent: "What is the weather in Lisbon", plan: nil) != nil)

        // Without a model the title comes from the operations, not the words.
        let question = record("but isn't this making two model calls", [
            ("s1", "search_files", ["pattern": "respond(to"], ["result": ["total_count": 2]]),
            ("r1", "read_file", ["path": "Hermes/WorkNarration.swift"], ["result": ["content": "x"]]),
        ])
        let item = entry(question)
        #expect(!item.title.lowercased().contains("isn't"))
        #expect(!item.title.lowercased().hasPrefix("but"))
        #expect(item.title == "Search project records")
        let shown = item.presentation
        #expect(!shown.subtitle.lowercased().contains("isn't"))
        #expect(!shown.summary.contains("Set out to"))
        #expect(!shown.summary.lowercased().contains("isn't this"))
        #expect(shown.summary.hasPrefix("I "))

        // A search-only question is named by its search.
        let search = record("hmm, where is examplehandle mentioned?", [
            ("s1", "search_files", ["pattern": "examplehandle"], ["result": ["total_count": 1234]]),
        ])
        let searchItem = entry(search)
        #expect(searchItem.title == "Search for examplehandle")
        #expect(searchItem.presentation.subtitle == "Searched for examplehandle and found 1234 matches")

        // A record saved earlier with a raw question as its title is re-normalized.
        var saved = question
        saved.taskTitle = "But isn't this making two model calls"
        #expect(entry(saved).title == "Search project records")
    }

    @Test func outcomeLineIsPastTenseFromConfirmedSteps() {
        let work = record("Review checkpoint files", [
            ("r1", "read_file", ["path": "GOAL.md"], ["result": ["content": "x"]]),
            ("s1", "search_files", ["pattern": "Swift files"], ["result": ["total_count": 0]]),
        ])
        let shown = entry(work).presentation
        #expect(shown.title == "Review checkpoint files")
        #expect(shown.subtitle == "Read GOAL.md and searched for Swift files and found no matches")
        #expect(shown.summary == "I read GOAL.md and searched for Swift files, which returned no matches.")
    }

    @Test func validatorRejectsConversationalAndCopiedTitles() {
        var work = ActivityWork(submission: "v", intent: ActivityWork.intentTitle("but isn't this making two model calls"))
        work.objective = ActivityWork.objective("but isn't this making two model calls")
        let read = op("read_file", ["path": "WorkNarration.swift"])
        work.reduce(.start)
        work.reduce(.callStarted("r1", read.label, operation: read))
        work.reduce(.callFinished("r1", read.label, .init(verdict: .succeeded), wire: true, operation: read))
        work.reduce(.ending(.complete, userRow: nil))
        let brief = SemanticBrief.make(record: UUID(), work: work, context: SemanticContext(), wantsTitle: true, currentTitle: nil)
        for bad in ["But isn't this making two model calls", "Isn't this making two model calls", "Is it making two model calls",
                    "Can you check the model calls", "Please check model calls", "Check the model calls?",
                    "So review the model calls"] {
            #expect(SemanticValidator.title(bad, brief: brief) == nil, "\(bad)")
        }
        #expect(SemanticValidator.title("Explain the model call flow", brief: brief) == "Explain the model call flow")
        let accepted = SemanticValidator.validate(SemanticDraft(title: "Explain the model call flow",
                                                                subtitle: "Set out to explain the model calls"), brief: brief)
        #expect(accepted.subtitle == nil)
        #expect(SemanticValidator.isOutcomeLine("Explained when the narration engine calls the model"))
        #expect(!SemanticValidator.isOutcomeLine("but isn't this making two model calls"))
        // The writer is told what shape to produce.
        #expect(SemanticBrief.instructions.contains("imperative verb phrase"))
        #expect(SemanticBrief.instructions.contains("past-tense"))
        #expect(SemanticBrief.instructions.contains("first person"))
    }

    // MARK: - 4. Step detail: what was done and what the result showed

    @Test func stepDetailSaysWhatWasDoneAndWhatTheResultShowed() throws {
        let output = "/home/sam\ntotal 68\ndrwxr-xr-x  5 sam sam 4096 .cache\ndrwxr-xr-x  3 sam sam 4096 .config"
        let work = record("Check the workspace for the Hermes project", [
            ("t1", "terminal", ["command": "pwd; ls -la ~", "workdir": "/srv/work"],
             ["result": ["output": output, "exit_code": 0], "duration_s": 0.192]),
            ("t2", "terminal", ["command": "cat missing.txt"], ["result": ["output": "No such file", "exit_code": 1]]),
        ])
        let item = entry(work)
        let first = try #require(work.stepDetail(item.steps[0].id))
        #expect(first.action == "Ran `pwd; ls -la ~` from `/srv/work`.")
        #expect(first.bullets == ["It finished and printed 4 lines of output."])
        #expect(first.metadata == "192 ms · Exit code 0")
        for point in first.bullets + [first.action] {
            #expect(!point.lowercased().contains("exited with code"))
            #expect(!point.contains(" ms"))
        }
        let failed = try #require(work.stepDetail(item.steps[1].id))
        #expect(failed.action == "Tried to run `cat missing.txt`.")
        #expect(failed.bullets.first == "The command failed with exit code 1.")
        #expect(item.steps[1].state == .failed)

        // Reads never quote file contents deterministically.
        let read = record("Review checkpoint files", [("r1", "read_file", ["path": "/private/fixture/GOAL.md"],
                                                         ["result": ["content": "PRIVATE FIXTURE OUTPUT"]])])
        let readDetail = try #require(read.stepDetail(entry(read).steps[0].id))
        #expect(readDetail.action == "Read `GOAL.md`." || readDetail.action == "Read `/private/fixture/GOAL.md`.")
        #expect(readDetail.bullets == ["The file was read."])
        #expect(!(readDetail.bullets + [readDetail.action]).joined().contains("PRIVATE"))
        // The excerpt is kept for the on-device writer only, bounded.
        // Structured, never the content: a size and a line count.
        #expect(read.calls[0].result?.excerpt == "File read: 1 line, 22 bytes. Content not kept.")
        #expect(read.calls[0].result?.excerpt?.contains("PRIVATE") == false)
    }

    @Test func excerptIsBoundedAndRedacted() throws {
        let raw = """
        Authorization: Bearer abc
        api_key=xyz
        ok /Users/someone/Projects/app/run.log
        key sk-abcdefghijklmnop1234
        contact sam@example.com
        """ + String(repeating: "\nline of output", count: 400)
        let excerpt = try #require(StepEvidence.excerpt(raw))
        #expect(excerpt.count <= StepEvidence.excerptLimit)
        #expect(!excerpt.contains("Bearer"))
        #expect(!excerpt.contains("xyz"))
        #expect(!excerpt.contains("someone"))
        #expect(excerpt.contains("~/Projects/app/run.log"))
        #expect(!excerpt.contains("sk-abcdefghijklmnop1234"))
        #expect(!excerpt.contains("sam@example.com"))
        #expect(StepEvidence.clean("export TOKEN=abc && run") == nil)
    }

    // MARK: - Step copy from the on-device writer: validated and fenced

    final class StepWriter: WorkNarrationWriter, @unchecked Sendable {
        var briefs: [StepBrief] = []
        var answer: (StepBrief) -> StepDraft? = { _ in nil }
        func write(_ request: WorkNarration.Request) async -> String? { nil }
        func writeActivity(_ brief: SemanticBrief) async -> SemanticDraft? { nil }
        func writeStep(_ brief: StepBrief) async -> StepDraft? {
            await MainActor.run { briefs.append(brief) }
            return answer(brief)
        }
    }

    @Test func stepCopyIsValidatedGroundedAndFenced() async throws {
        let output = "/home/sam\ntotal 68\n.cache\n.config"
        let work = record("Check the workspace for the Hermes project", [
            ("t1", "terminal", ["command": "pwd; ls -la ~; find . -maxdepth 2 -name hermes"],
             ["result": ["output": output, "exit_code": 0]]),
        ])
        let call = work.calls[0]
        let brief = try #require(StepBrief.make(record: UUID(), work: work, call: call))
        #expect(brief.prompt.contains("OUTPUT:"))
        #expect(brief.prompt.contains("total 68"))
        let good = StepDraft(title: "Checked workspace for Hermes project",
                             result: "No Hermes project at depth 2",
                             bullets: ["Current directory is ~", "The home folder has 68 entries, including .cache and .config",
                                       "There are 99 projects"])
        let copy = try #require(StepValidator.validate(good, brief: brief))
        #expect(copy.title == "Checked workspace for Hermes project")
        // A number the output never showed is dropped.
        #expect(copy.bullets.count == 2)
        #expect(copy.matches(call))
        // Rejected: a gerund (live) title, a question, an invented count,
        // a credential, and a failure the result does not show.
        for bad in ["Checking workspace for Hermes", "Did it find the Hermes project?", "Checked 12 Hermes workspaces",
                    "Checked workspace token for Hermes", "Failed to check workspace for Hermes"] {
            #expect(StepValidator.validate(StepDraft(title: bad), brief: brief) == nil, "\(bad)")
        }

        // Through the production engine: the copy lands on the step and
        // titles it; the step detail shows its bullets.
        let writer = StepWriter()
        writer.answer = { _ in good }
        let presence = PresenceStore(persistHistory: false)
        ActivityNarrationRuntime.installIfNeeded(for: presence, writer: writer, refinementInterval: .zero)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|steps", prompt: "Check the workspace for the Hermes project",
                                          submission: "s1", legacy: false)
        presence.updateWork(id) { $0 = work }
        await waitUntil { presence.activity(id)?.work?.calls.first?.stepCopy != nil }
        let item = try #require(presence.activity(id))
        #expect(item.steps.first?.title == "Checked workspace for Hermes project")
        #expect(item.steps.first?.detail == "No Hermes project at depth 2")
        let detail = try #require(item.work?.stepDetail(item.steps[0].id))
        #expect(detail.bullets == copy.bullets)

        // A copy written for an older completion never lands on a newer one.
        var newer = try #require(item.work)
        newer.calls[0].stepCopy = nil
        newer.calls[0].completionSequence = 99
        #expect(!ActivityNarrationEngine.stepIsFenced(current: newer, brief: brief))
    }
}
