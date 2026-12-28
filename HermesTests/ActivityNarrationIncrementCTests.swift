import Foundation
import Testing
@testable import Hermes

@MainActor
@Suite(.serialized)
struct ActivityNarrationIncrementCTests {
    // MARK: - Helpers

    /// A writer stub that records requests and answers with fixed text, so
    /// the fencing and the wiring can be tested without the on-device model.
    @MainActor
    final class StubWriter: WorkNarrationWriter {
        var titleResult: String?
        var operationResult: String?
        private(set) var requests: [WorkNarration.Request] = []

        init(title: String? = nil, operation: String? = nil) {
            titleResult = title
            operationResult = operation
        }

        func write(_ request: WorkNarration.Request) async -> String? {
            requests.append(request)
            if request.purpose == .title { return titleResult }
            return operationResult
        }
    }

    @MainActor
    final class DelayedTitleWriter: WorkNarrationWriter {
        var pending: [(WorkNarration.Request, CheckedContinuation<String?, Never>)] = []
        func write(_ request: WorkNarration.Request) async -> String? {
            guard request.purpose == .title else { return nil }
            return await withCheckedContinuation { pending.append((request, $0)) }
        }
        func answer(_ index: Int, _ text: String?) { pending[index].1.resume(returning: text) }
    }

    @Test func changedPlanRejectsStaleTitleAndShowsFreshTitleWhileRunning() async throws {
        let writer = DelayedTitleWriter()
        let presence = PresenceStore(persistHistory: false)
        ActivityNarrationRuntime.installIfNeeded(for: presence, writer: writer)
        ActivityNarrationRuntime.installIfNeeded(for: presence, writer: StubWriter(title: "Wrong replacement"))
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "plan", prompt: "Do a bunch of unrelated things around the house and then report back", submission: "plan", legacy: false)
        await waitUntil { writer.pending.count == 1 }
        #expect(writer.pending.count == 1)
        presence.updateWork(id) { $0.plan = [.init(content: "Review the Activity eligibility logic", status: "in_progress")] }
        await waitUntil { writer.pending.count == 2 }
        guard writer.pending.count == 2 else { writer.answer(0, nil); Issue.record("New plan did not request a fresh title"); return }
        writer.answer(0, "Review earlier task")
        await Task.yield()
        #expect(presence.activity(id)?.title != "Review earlier task")
        writer.answer(1, "Review Activity eligibility")
        await waitUntil { presence.activity(id)?.title == "Review Activity eligibility" }
        #expect(presence.activity(id)?.title == "Review Activity eligibility")
        #expect(presence.activity(id)?.complete == false)
    }

    @MainActor
    func waitUntil(_ timeout: Duration = .seconds(3),
                  _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return }
            await Task.yield()
        }
    }

    func call(_ id: String, _ operation: ActivityWork.Operation,
              result: ActivityWork.Result? = nil,
              completionSequence: Int? = nil,
              started: Bool = true) -> ActivityWork.Call {
        ActivityWork.Call(id: id, title: operation.label, operationKind: operation.kind,
                        specific: operation.specific, evidence: operation.evidence,
                        started: started, result: result, completionSequence: completionSequence)
    }

    func commandCall(_ id: String, _ operation: ActivityWork.Operation,
                     result: ActivityWork.Result? = nil,
                     completionSequence: Int? = nil) -> ActivityWork.Call {
        call(id, operation, result: result, completionSequence: completionSequence)
    }

    func succeeded(code: Int? = 0, duration: Double? = 1.0,
                   matches: Int? = nil) -> ActivityWork.Result {
        ActivityWork.Result(verdict: code == nil ? .unknown : (code == 0 ? .succeeded : .failed),
                          exitCode: code, returnedMatches: matches, durationSeconds: duration)
    }

    func failed(code: Int? = 1, duration: Double? = 12.5) -> ActivityWork.Result {
        ActivityWork.Result(verdict: .failed, exitCode: code, durationSeconds: duration)
    }

    func entry(_ work: ActivityWork) -> ProfileActivity {
        var entry = ProfileActivity(kind: .chat, title: "", summary: "", complete: false, conversation: "c")
        work.project(&entry)
        entry.work = work
        return entry
    }

    func work(_ intent: String, _ calls: [ActivityWork.Call],
              plan: [ActivityWork.PlanItem]? = nil, execution: ActivityWork.Execution? = nil) -> ActivityWork {
        var work = ActivityWork(submission: "submission", intent: intent)
        work.calls = calls
        work.plan = plan
        work.execution = execution
        work.phase = .complete
        return work
    }

    func activitySteps(_ presence: PresenceStore, _ id: UUID) -> [ProfileStep]? {
        presence.activity(id)?.steps
    }

    func terminal(_ command: String) -> ActivityWork.Operation? {
        ActivityWork.operation(name: "terminal", args: ["command": command])
    }

    // MARK: - Independent presentation surfaces

    @Test func activityProgressUsesOwnOperationNotPillWidth() {
        let long = "Reading the application configuration file"
        var item = ActivityWork.Call(id: "read", title: long, operationKind: .reading,
                                     specific: true, started: true)
        var record = ActivityWork(submission: "s", intent: "Review configuration")
        record.phase = .running
        record.calls = [item]
        #expect(record.activityProgressLine == long)
        #expect(record.liveOperation != long, "Activity copy must not inherit the pill width")
        #expect(entry(record).liveLabel == long)
        let rowID = item.row
        item.result = succeeded()
        record.calls = [item]
        #expect(record.activityProgressLine == "Thinking")
        record.phase = .complete
        let settled = entry(record)
        #expect(settled.liveLabel == nil)
        #expect(settled.steps.first?.id == rowID)
    }

    @Test func confirmedNarrationUsesPastTenseAcrossSurfaces() {
        var call = ActivityWork.Call(id: "edit", title: "Running a command", operationKind: .command,
                                     evidence: ["layout"], narrated: "Editing layout", started: true)
        #expect(ActivityWork.narratedAccomplishment(call) == nil)
        call.result = succeeded()
        let record = work("Review layout", [call])
        let projected = entry(record)
        #expect(projected.steps.first?.title == "Edited layout")
        #expect(record.feedResult == "Edited layout")
        #expect(record.completionSummary == "Edited layout")
        #expect(record.retrospective == "I edited layout.")
        call.result = failed()
        let failedRecord = work("Review layout", [call])
        #expect(ActivityWork.narratedAccomplishment(call) == nil)
        #expect(failedRecord.feedResult == nil)
        #expect(entry(failedRecord).steps.first?.state == .failed)
    }

    @Test func activityMotionTracksExecutionNotStaleCopy() {
        var record = ActivityWork(submission: "s", intent: "Review files")
        record.phase = .running
        let running = entry(record)
        #expect(running.showsActivityMotion)
        for phase: ActivityWork.Phase in [.paused, .complete, .failed, .interrupted, .unknown] {
            record.phase = phase
            var item = entry(record)
            item.liveLabel = "Stale running label"
            #expect(!item.showsActivityMotion, "Settled/paused work must not animate: \(phase)")
        }
    }

    @Test func feedSubtitleDoesNotHideFailureBehindSuccess() {
        var item = ProfileActivity(kind: .task, title: "Review files", summary: "Read one file", complete: true)
        item.outcome = "Failed"
        #expect(ProfileView.feedSubtitle(for: item) == "Failed")
        item.outcome = nil
        item.steps = [ProfileStep(title: "Read one file", detail: "", state: .done),
                      ProfileStep(title: "Read another", detail: "", state: .pending)]
        #expect(ProfileView.feedSubtitle(for: item) == "1 step unconfirmed")
    }

    @Test func internalCallsRemainHiddenAfterPersistenceRoundTrip() throws {
        var record = ActivityWork(submission: "s", intent: "Review files")
        record.phase = .running
        record.calls = [
            .init(id: "plan", title: "Recording todo list", operationKind: .other,
                  specific: true, planning: true, started: true),
            .init(id: "discovery", title: "Looking up tools", operationKind: .other,
                  specific: true, housekeeping: true, started: true)
        ]
        #expect(!record.eligible)
        let restored = try JSONDecoder().decode(ActivityWork.self, from: JSONEncoder().encode(record))
        #expect(restored == record)
        #expect(!restored.eligible)
        #expect(entry(restored).steps.isEmpty)
        #expect(restored.activityProgressLine == "Thinking")
    }

    @Test func independentRecordsDoNotShareNarrationDeduplicationKeys() async {
        let writer = StubWriter(title: "Inspect layout")
        let presence = PresenceStore(persistHistory: false)
        ActivityNarrationRuntime.installIfNeeded(for: presence, writer: writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let a = presence.newActivityWork(conversation: "a", prompt: "Review layout", submission: "a", legacy: false)
        let b = presence.newActivityWork(conversation: "b", prompt: "Review layout", submission: "b", legacy: false)
        await waitUntil { presence.activity(a)?.title == "Inspect layout" && presence.activity(b)?.title == "Inspect layout" }
        #expect(presence.activity(a)?.title == "Inspect layout")
        #expect(presence.activity(b)?.title == "Inspect layout")
        #expect(writer.requests.filter { $0.purpose == .title }.count == 2)
    }

    // MARK: - 3. Meaningful task titles

    @Test func longPromptGetsConciseTitleNotItsOpeningSentence() async throws {
        let long = "Please help me with the Activity screen. Investigate why internal continuation eligibility is not applied when a background callback resumes a task after a long delay, and check that the record reconciles from a cold start."
        let title = try #require(WorkNarration.deterministicTitle(intent: long, plan: nil))
        #expect(title.count <= 60)
        #expect(title.lowercased() != "help me with the activity screen")
        #expect(!title.lowercased().hasPrefix("please help"))
        #expect(title.lowercased().contains("reconcil") || title.lowercased().contains("eligibility")
                || title.lowercased().contains("investigat"), "got: \(title)")
    }

    @Test func titleFallsBackToTheFirstPlanItemWhenThereIsOne() async throws {
        // The plan is the fallback when the request names no task of its
        // own. A first plan item is often only the first step, so a
        // request that does name a task keeps its own title.
        let title = try #require(WorkNarration.deterministicTitle(
            intent: nil,
            plan: ["Review the Activity eligibility logic", "Run the test suite"]))
        #expect(title == "Review the Activity eligibility logic")
        let requested = try #require(WorkNarration.deterministicTitle(
            intent: "Do a bunch of unrelated things around the house and then report back",
            plan: ["Review the Activity eligibility logic", "Run the test suite"]))
        #expect(requested != "Review the Activity eligibility logic")
    }

    @Test func titleIsNeverTheGenericFallbackForCompletedWork() async throws {
        // A record with evidence must not project "Working on a task".
        let work = self.work("Investigate the Activity eligibility logic",
                           [commandCall("c1", try #require(terminal("swift test")),
                                        result: succeeded())])
        #expect(entry(work).title == "Investigate the Activity eligibility logic")
        #expect(entry(work).title != "Working on a task")
        #expect(entry(work).title != "Hermes is working")
    }

    @Test func titleIsDeterministicForTheSameIntent() async throws {
        let intent = "Fix background task grouping"
        #expect(WorkNarration.deterministicTitle(intent: intent, plan: nil)
                == WorkNarration.deterministicTitle(intent: intent, plan: nil))
        #expect(WorkNarration.deterministicTitle(intent: intent, plan: nil) == "Fix background task grouping")
        #expect(WorkNarration.deterministicTitle(intent: "  ", plan: nil) == nil)
    }

    /// A store with an engine bound to it, so a test drives the real
    /// reconciliation and fencing with an injected writer.
    private func store(with writer: WorkNarrationWriter) -> PresenceStore {
        let presence = PresenceStore()
        ActivityNarrationRuntime.install(
            ActivityNarrationEngine(writer: writer) { id, change in
                presence.updateWork(id, change)
            }, for: presence)
        return presence
    }

    @Test func untitledRemoteTurnGetsAnActionTitleBeforeCompletion() async throws {
        let stub = StubWriter(title: "Review Layout")
        let presence = store(with: stub)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        func event(_ type: String, _ payload: [String: Any] = [:]) -> [String: Any] {
            ["type": type, "session_id": "runtime", "authority_epoch": 1,
             "execution_generation": 1, "admission_id": "remote-admission", "payload": payload]
        }
        let record = try #require(presence.applyActivity(event("message.start"), conversation: "remote",
                                                          session: "runtime", canonical: true, preferred: nil))
        _ = presence.applyActivity(event("tool.start", ["tool_call_id": "read", "name": "read_file",
                                                         "args": ["path": "Layout.swift"]]), conversation: "remote",
                                   session: "runtime", canonical: true, preferred: nil)
        let active = try #require(presence.activity(record))
        #expect(!active.complete)
        #expect(active.title == "Review project files")
        #expect(active.liveLabel == "Reading Layout.swift")
        await waitUntil(.milliseconds(500)) { presence.activity(record)?.title == "Review Layout" }
        #expect(stub.requests.contains { $0.purpose == .title })
        #expect(presence.activity(record)?.title == "Review Layout")
        #expect(presence.activity(record)?.complete == false)
    }

    @Test func activityTitleDoesNotEchoAComplaintOrAFirstPersonScheduleQuery() {
        #expect(WorkNarration.deterministicTitle(intent: "I still see the box racing the text", plan: nil) == nil)
        #expect(WorkNarration.deterministicTitle(intent: "Find what I have on Saturday", plan: nil) == "Check Saturday’s schedule")
    }

    // MARK: - 3b. The title survives continuations and is not inherited elsewhere

    @Test func establishedTitleSurvivesAContinuationWake() async throws {
        let stub = StubWriter(title: "Investigate Activity eligibility")
        let presence = store(with: stub)
        let id = try presence.newActivityWork(conversation: "c1", prompt: "Investigate the Activity eligibility logic",
                                        submission: "s1", legacy: false)
        await waitUntil { presence.activity(id)?.title == "Investigate Activity eligibility" }
        #expect(presence.activity(id)?.title == "Investigate Activity eligibility")

        // A background callback continues the same execution with a new
        // child call; the established title must not be replaced by a
        // deterministic or generic label.
        let child = try #require(terminal("swift test"))
        try presence.updateWork(id) { work in
            work.execution = ActivityWork.Execution(authority: 1, generation: 2, admission: "adm-1")
            work.phase = .running
            work.calls.append(commandCall("child", child, result: succeeded(duration: 2)))
        }
        #expect(presence.activity(id)?.title == "Investigate Activity eligibility")
        #expect(stub.requests.filter { $0.purpose == .title }.count == 1)
    }

    @Test func titleIsNotInheritedFromAnotherExecution() async throws {
        var local = ActivityWork(submission: "s", intent: "Investigate Activity eligibility")
        local.taskTitle = "Investigate Activity eligibility"
        local.execution = ActivityWork.Execution(authority: 1, generation: 1, admission: "a")
        local.calls = [commandCall("local", try #require(terminal("swift test")),
                                 result: succeeded())]
        var remote = ActivityWork(submission: "s", intent: "Investigate Activity eligibility")
        remote.taskTitle = "Remote title"
        remote.execution = ActivityWork.Execution(authority: 2, generation: 2, admission: "b")
        remote.calls = [commandCall("remote", try #require(terminal("git status")),
                                  result: succeeded())]

        local.merge(remote)
        #expect(local.taskTitle == "Investigate Activity eligibility")
        #expect(local.calls.contains { $0.id == "local" } || local.calls.contains { $0.id == "remote" })
    }

    @Test func titleIsInheritedWhenTheExecutionMatches() async throws {
        var local = ActivityWork(submission: "s", intent: "Investigate Activity eligibility")
        local.execution = ActivityWork.Execution(authority: 1, generation: 2, admission: "a")
        var remote = ActivityWork(submission: "s", intent: "Investigate Activity eligibility")
        remote.taskTitle = "Remote title"
        remote.execution = ActivityWork.Execution(authority: 1, generation: 2, admission: "a")

        local.merge(remote)
        #expect(local.taskTitle == "Remote title")
    }

    // MARK: - 4. Semantic operation descriptions

    @Test func unfamiliarCommandGetsHonestGroundedDescription() async throws {
        let operation = try #require(terminal("frobnicate --dry-run"))
        #expect(operation.label == "Running frobnicate")
        let call = commandCall("c1", operation, result: succeeded())
        #expect(ActivityWork.groundedDescription(call) == "Ran frobnicate.")
        #expect(ActivityWork.groundedDescription(call, period: false) == "Ran frobnicate")

        // A shell builtin or a metacharacter line is still honest, just unnamed.
        let builtin = try #require(terminal("echo hello"))
        #expect(builtin.label == "Running a command")
        let generic = commandCall("c2", builtin, result: succeeded())
        #expect(ActivityWork.groundedDescription(generic) == "Ran a command.")
        #expect(generic.title == "Running a command")

        let assigned = try #require(terminal("FOO=bar frobnicate"))
        #expect(assigned.label == "Running a command")
        #expect(ActivityWork.isGenericDescription(commandCall("c3", assigned, result: succeeded())))
    }

    @Test func failedCommandStatesTheRealOutcomeFromTheResult() async throws {
        let operation = try #require(terminal("swift test"))
        #expect(operation.label == "Checking test results")
        let call = commandCall("c1", operation, result: failed(code: 1, duration: 12.5))
        #expect(call.result?.verdict == .failed)
        #expect(ActivityWork.groundedDescription(call) == "Attempted to check test results.")
        #expect(!ActivityWork.groundedDescription(call)!.contains("successfully"))

        var entry = ProfileActivity(kind: .chat, title: "", summary: "", complete: false, conversation: "c")
        var work = ActivityWork(submission: "s", intent: "Run the regression tests")
        work.calls = [call]
        work.project(&entry)
        let step = try #require(entry.steps.first)
        #expect(step.title == "Attempted to check test results")
        let explanation = work.stepExplanation(step.id)
        #expect(explanation?.first == "Attempted to check test results.")
        #expect(explanation?.last == "The command exited with code 1 in 12.5 s.")
    }

    @Test func successfulCommandDescribesWhatItRanNotWhatItWasMeantToDo() async throws {
        let operation = try #require(terminal("git status --short"))
        #expect(operation.label == "Reviewing repository changes")
        let call = commandCall("c1", operation, result: succeeded(code: 0, duration: 0.4))
        #expect(ActivityWork.groundedDescription(call) == "Reviewed repository changes.")
        #expect(call.result?.returnedMatches == nil)  // no count is invented for git status

        var entry = ProfileActivity(kind: .chat, title: "", summary: "", complete: false, conversation: "c")
        var work = ActivityWork(submission: "s", intent: "Check the repository state")
        work.calls = [call]
        work.project(&entry)
        #expect(entry.steps.first?.detail == "Reviewed repository changes")
    }

    @Test func searchDescriptionUsesTheQueryAndTheRecordedYield() async throws {
        let operation = try #require(ActivityWork.operation(
            name: "search_files",
            args: ["query": "ActivityWork", "path": "/repo/Hermes"]))
        #expect(operation.label == "Searching for ActivityWork")
        let call = commandCall("c1", operation,
                             result: ActivityWork.Result(verdict: .succeeded, exitCode: 0,
                                                        returnedMatches: 12, durationSeconds: 0.8))
        #expect(ActivityWork.groundedDescription(call) == "Searched for ActivityWork.")
        let work = self.work("Search the codebase", [call])
        let explanation = work.stepExplanation(entry(work).steps.first!.id)
        #expect(explanation?.first == "Searched for ActivityWork.")
        #expect(explanation?.last == "The search returned 12 matches in 800 ms.")
    }

    // MARK: - 3/4. Retrospective enrichment, fencing and fallback

    @Test func retrospectiveEnrichmentUpdatesOnlyItsOwnStepAndOnlyWhenConfirmed() async throws {
        let generic = ActivityWork.Call(id: "generic", title: "Running a command", operationKind: .command,
                                      specific: false, evidence: ["frobnicate"],
                                      result: succeeded(code: 0, duration: 0.7), completionSequence: 2)
        let read = commandCall("read", try #require(terminal("cat README.md")),
                             result: succeeded(code: 0, duration: 0.4), completionSequence: 1)
        let stub = StubWriter(operation: "Ran frobnicate on the target tree")
        let presence = store(with: stub)
        let id = try presence.newActivityWork(conversation: "c2", prompt: "Investigate the build",
                                        submission: "s2", legacy: false)
        try presence.updateWork(id) { work in
            work.intent = "Investigate the build"
            work.calls = [read, generic]
        }
        await waitUntil { presence.activity(id)?.work?.calls.first(where: { $0.id == "generic" })?.enriched != nil }
        let activity = try #require(presence.activity(id))
        let enriched = try #require(activity.work?.calls.first(where: { $0.id == "generic" })?.enriched)
        #expect(enriched == "Ran frobnicate on the target tree")
        // The other step is untouched by the enrichment: it still carries
        // its own structured description, not the retrospective phrase.
        let readDescription = try #require(ActivityWork.groundedDescription(read))
        #expect(activity.steps.first(where: { $0.toolID == "read" })?.title
                == readDescription.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
        #expect(activity.steps.first(where: { $0.toolID == "read" })?.detail
                == ActivityWork.groundedDescription(read, period: false))
        let request = try #require(stub.requests.first { $0.retrospective })
        #expect(request.outcome == "succeeded")
        #expect(request.evidence == ["frobnicate"])
    }

    @Test func retrospectiveEnrichmentIsFencedToConfirmedOutcomes() async throws {
        let unconfirmed = ActivityWork.Call(id: "unconfirmed", title: "Running a command",
                                          operationKind: .command, specific: false,
                                          evidence: ["frobnicate"], result: nil, completionSequence: 1)
        let failed = ActivityWork.Call(id: "failed", title: "Running a command",
                                     operationKind: .command, specific: false,
                                     evidence: ["frobnicate"],
                                     result: failed(code: 2, duration: 0.5), completionSequence: 2)
        let stub = StubWriter(operation: nil)  // never lands, but the request is still made
        let presence = store(with: stub)
        let id = try presence.newActivityWork(conversation: "c3", prompt: "Investigate the build",
                                        submission: "s3", legacy: false)
        try presence.updateWork(id) { work in
            work.intent = "Investigate the build"
            work.calls = [unconfirmed, failed]
        }
        await waitUntil { stub.requests.contains { $0.retrospective } }
        let retrospective = stub.requests.filter { $0.retrospective }
        #expect(retrospective.count == 1)  // the unconfirmed call asks for nothing
        #expect(retrospective.first?.outcome == "failed, exit code 2")
        let calls = try #require(presence.activity(id)?.work?.calls)
        #expect(calls.first { $0.id == "unconfirmed" }?.enriched == nil)
        #expect(calls.first { $0.id == "failed" }?.enriched == nil)
        let failedStep = try #require(activitySteps(presence, id)?.first { $0.toolID == "failed" })
        #expect(failedStep.detail == "Command failed (exit code 2)")
        let unconfirmedStep = try #require(activitySteps(presence, id)?.first { $0.toolID == "unconfirmed" })
        #expect(unconfirmedStep.title == "Running a command")
        #expect(try #require(presence.activity(id)?.work?.calls.first { $0.id == "unconfirmed" })?.enriched == nil)
    }

    @Test func fastOperationKeepsItsImmediateDescriptionWhenEnrichmentDoesNotLand() async throws {
        let generic = ActivityWork.Call(id: "generic", title: "Running a command", operationKind: .command,
                                      specific: false, evidence: ["frobnicate"],
                                      result: succeeded(code: 0, duration: 0.7), completionSequence: 1)
        let stub = StubWriter(operation: nil)  // the writer never lands
        let presence = store(with: stub)
        let id = try presence.newActivityWork(conversation: "c4", prompt: "Investigate the build",
                                        submission: "s4", legacy: false)
        try presence.updateWork(id) { work in
            work.intent = "Investigate the build"
            work.calls = [generic]
        }
        await waitUntil { !stub.requests.isEmpty }
        await waitUntil { presence.activity(id)?.work?.calls.first(where: { $0.id == "generic" })?.enriched == nil }
        let activity = try #require(presence.activity(id))
        let step = try #require(activity.steps.first)
        #expect(step.title == "Ran a command")
        #expect(step.detail == "Ran a command")
        #expect(activity.work?.calls.first?.enriched == nil)
    }

    @Test func noPaidInferencePathExists() async throws {
        #expect(await WorkNarration.write(WorkNarration.Request(purpose: .title, intent: "Investigate the Activity eligibility logic",
                                   operation: nil, kind: nil),
                                   using: nil) == nil)
        // With no writer the record still gets a deterministic title, and
        // nothing is asked of a model.
        let presence = PresenceStore()
        let id = try presence.newActivityWork(conversation: "c5", prompt: "Investigate the Activity eligibility logic",
                                        submission: "s5", legacy: false)
        #expect(presence.activity(id)?.title == "Investigate the Activity eligibility logic")
    }

    @Test func engineIsIdempotentAndDoesNotAskTwiceForOneTitle() async throws {
        let stub = StubWriter(title: "Investigate Activity eligibility")
        let presence = store(with: stub)
        let id = try presence.newActivityWork(conversation: "c6", prompt: "Investigate the Activity eligibility logic",
                                        submission: "s6", legacy: false)
        await waitUntil { presence.activity(id)?.title == "Investigate Activity eligibility" }
        let noop = try #require(terminal("true"))
        for _ in 0..<5 {
            try presence.updateWork(id) { work in
                work.calls.append(commandCall("extra\(Int(Date().timeIntervalSince1970 * 1000))",
                                            noop, result: succeeded(duration: 0.1)))
            }
        }
        #expect(stub.requests.filter { $0.purpose == .title }.count == 1)
    }
}