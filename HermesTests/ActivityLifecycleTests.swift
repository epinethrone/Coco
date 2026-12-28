import Foundation
import Testing
@testable import Hermes

@MainActor
@Suite(.serialized)
struct ActivityLifecycleTests {

    @Test func specializedToolLabelsAreGroundedInKnownOperations() {
        let mail = ActivityWork.operation(name: "connectors__gmail__SEND_EMAIL", args: [:])
        #expect(mail.iconKind == .mail)
        #expect(mail.label == "Sending an email")
        let cron = ActivityWork.operation(name: "tool_call", args: [
            "calls": [["name": "cronjob_manage", "arguments": ["action": "create", "schedule": "in 30m"]]]
        ])
        #expect(cron.iconKind == .reminder)
        #expect(cron.label == "Scheduling a reminder")
        let web = ActivityWork.operation(name: "tool_call", args: [
            "calls": [["name": "web_search", "arguments": ["query": "weather"]]]
        ])
        #expect(web.kind == .lookup)
        #expect(web.label == "Looking up weather")
        var work = ActivityWork(phase: .complete)
        work.reduce(.callStarted("mail", mail.label, operation: mail))
        work.reduce(.callFinished("mail", mail.label, .init(verdict: .succeeded), wire: true))
        #expect(work.feedResult == "Sent an email")
        #expect(work.completionSummary == "Sent an email")
    }

    @Test func explicitInnerFailureOutweighsOuterSuccess() {
        #expect(ActivityWork.Result.decode(["is_error": false, "result": ["success": false]]).verdict == .failed)
        #expect(ActivityWork.Result.decode(["is_error": false, "result": ["error": ["code": "FAILED"]]]).verdict == .failed)
        #expect(ActivityWork.Result.decode(["is_error": false, "result": ["exit_code": 1]]).verdict == .failed)
        #expect(ActivityWork.Result.decode(["name": "tool_call", "is_error": false, "result": [
            "error_count": 1, "success_count": 1, "total_count": 2,
            "results": [["index": 0, "response": "ok"], ["index": 1, "error": ["code": "FAILED"]]]
        ]]).verdict == .failed)
        #expect(ActivityWork.Result.decode(["name": "tool_call", "result": [
            "error_count": 0, "success_count": 1, "total_count": 1,
            "results": [["index": 0, "response": "ok"]]
        ]]).verdict == .succeeded)
    }

    @Test func historyRepairsGenericOperationWithoutReplacingLiveReceipt() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "repair-mail", prompt: "Send an email", submission: nil, legacy: false)
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("mail", "Using a connected app"))
            work.reduce(.callFinished("mail", "Using a connected app", .init(verdict: .succeeded), wire: true))
            work.reduce(.ending(.complete, userRow: nil))
        }
        let before = try #require(h.presence.activity(id)?.work?.calls.first?.row)
        let rows: [[String: Any]] = [
            ["role": "assistant", "tool_calls": [["id": "mail", "function": [
                "name": "connectors__gmail__SEND_EMAIL", "arguments": "{}"
            ]]]],
            ["role": "tool", "tool_call_id": "mail", "content": #"{"success":false}"#]
        ]
        h.presence.reconcileActivityHistory(rows, conversation: "repair-mail")
        let repaired = try #require(h.presence.activity(id))
        #expect(repaired.work?.calls.first?.row == before)
        #expect(repaired.work?.calls.first?.title == "Sending an email")
        #expect(repaired.work?.calls.first?.result?.verdict == .succeeded)
        #expect(repaired.work?.calls.first?.wireVerdict == true)
        #expect(ActivityArtwork.settledKind(for: repaired) == .mail)
        h.presence.reconcileActivityHistory(rows, conversation: "repair-mail")
        #expect(h.presence.activity(id) == repaired)
        let restored = try JSONDecoder().decode(ProfileActivity.self, from: JSONEncoder().encode(repaired))
        #expect(ActivityArtwork.settledKind(for: restored) == .mail)
    }

    @Test func historyCannotRepairAReusedCallIdentity() {
        let h = ChatHarness()
        for prompt in ["First task", "Second task"] {
            let id = h.presence.newActivityWork(conversation: "collision", prompt: prompt, submission: nil, legacy: false)
            h.presence.updateWork(id) { work in
                work.reduce(.callStarted("same", "Working on the task"))
                work.reduce(.ending(.unknown, userRow: nil))
            }
        }
        let before = h.presence.activities
        let rows: [[String: Any]] = [
            ["role": "assistant", "tool_calls": [["id": "same", "function": ["name": "connectors__gmail__SEND_EMAIL", "arguments": "{}"]]]],
            ["role": "tool", "tool_call_id": "same", "content": #"{"success":true}"#]
        ]
        h.presence.reconcileActivityHistory(rows, conversation: "collision")
        #expect(h.presence.activities == before)
    }

    @Test func historyCannotCombineDifferentGroupsWithTheSameCallIdentity() {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "group-collision", prompt: "Task", submission: nil, legacy: false)
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("same", "Working on the task"))
            work.reduce(.ending(.unknown, userRow: nil))
        }
        let before = h.presence.activity(id)
        let rows: [[String: Any]] = [
            ["role": "assistant", "tool_calls": [["id": "same", "function": ["name": "connectors__gmail__SEND_EMAIL", "arguments": "{}"]]]],
            ["role": "user", "row_id": "different", "content": "Another task"],
            ["role": "tool", "tool_call_id": "same", "content": #"{"success":true}"#]
        ]
        h.presence.reconcileActivityHistory(rows, conversation: "group-collision")
        #expect(h.presence.activity(id) == before)
    }

    @Test func ambiguousCallCannotBindAnUnrelatedUserTurn() {
        let h = ChatHarness()
        let first = h.presence.newActivityWork(conversation: "ambiguous-owner", prompt: "First task", submission: nil, legacy: false)
        let second = h.presence.newActivityWork(conversation: "ambiguous-owner", prompt: "Second task", submission: nil, legacy: false)
        h.presence.updateWork(first) { work in
            work.reduce(.callStarted("shared", "Working on the task"))
            work.reduce(.ending(.unknown, userRow: nil))
        }
        h.presence.updateWork(second) { work in
            work.userRow = "other-user"
            work.reduce(.callStarted("shared", "Working on the task"))
            work.reduce(.ending(.unknown, userRow: nil))
        }
        let before = h.presence.activities
        let rows: [[String: Any]] = [
            ["role": "user", "row_id": "unrelated-user", "content": "Send an email"],
            ["role": "assistant", "tool_calls": [
                ["id": "shared", "function": ["name": "terminal", "arguments": "{}"]],
                ["id": "new", "function": ["name": "connectors__gmail__SEND_EMAIL", "arguments": "{}"]]
            ]],
            ["role": "tool", "tool_call_id": "new", "content": #"{"success":true}"#]
        ]
        h.presence.reconcileActivityHistory(rows, conversation: "ambiguous-owner")
        #expect(h.presence.activities == before)
    }

    @Test func canonicalFailureIsOneFailedStepWithoutPayload() {
        let h = ChatHarness()
        let start: [String: Any] = ["type": "tool.start", "payload": ["tool_id": "a", "name": "terminal", "args": ["command": "false"]]]
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(start)
        h.chat.handleEvent(start)
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": "a", "name": "terminal", "is_error": true,
                                                                 "result": "{\"exit_code\":1,\"output\":\"private result\"}"]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "Only in chat."]])
        let item = h.presence.activities.first
        #expect(item?.steps.count == 1)
        #expect(item?.steps.first?.state == .failed)
        #expect(item?.steps.first?.detail.contains("private result") == false)
        #expect(item?.paragraph.isEmpty == true)
    }

    @Test func completionNeverSettlesAUnlikeCall() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "waiting", "name": "terminal"]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": "other", "name": "terminal", "result": ["exit_code": 0]]])
        #expect(h.presence.activities.first?.steps.first(where: { $0.toolID == "waiting" })?.state == .current)
    }
    private typealias Fixture = ActivityCheckpointFixture

    @Test func capturedEightCallsSurviveActualParkingAndColdReconciliation() async throws {
        let h = ChatHarness()
        h.gateway.canonical = true
        h.gateway.reply = ["admission_id": "checkpoint-admission"]
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        #expect(await h.chat.submit(text: Fixture.intent, attachments: []))
        let optimistic = try #require(h.presence.activities.first)
        let actualSubmission = try #require(optimistic.work?.submission)
        #expect(h.gateway.calls.first?.params["submission_id"] as? String == actualSubmission)
        func receiptForThisSend(_ event: [String: Any]) -> [String: Any] {
            var event = event
            if var payload = event["payload"] as? [String: Any], var receipt = payload["persisted_turn"] as? [String: Any],
               receipt["submission_id"] as? String == Fixture.submission {
                receipt["submission_id"] = actualSubmission
                payload["persisted_turn"] = receipt
                event["payload"] = payload
            }
            return event
        }
        h.chat.handleEvent(Fixture.foreground[0])
        var priorStart = Fixture.foreground[1]
        priorStart["execution_generation"] = 0
        priorStart["admission_id"] = "prior-admission"
        h.presence.applyActivity(priorStart, conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        var priorStop = try #require(Fixture.parked.last)
        priorStop["execution_generation"] = 0
        priorStop["admission_id"] = "prior-admission"
        h.chat.handleEvent(priorStop)
        #expect(h.presence.activity(optimistic.id)?.work?.phase == .submitted)
        #expect(h.chat.isStreaming)
        for frame in Fixture.foreground.dropFirst() { h.chat.handleEvent(frame) }
        #expect(h.presence.activity(optimistic.id)?.steps.map(\.state) == [.done, .done, .current])

        h.chat.parkRunIfRunning()
        try #require(h.chat.backgroundRuns[Fixture.conversation] != nil)
        h.chat.shownID = "other-conversation"
        h.chat.runtimeID = "other-session"
        let other = h.presence.newActivityWork(conversation: "other-conversation", prompt: "Other work", submission: "other", legacy: false)
        let otherBefore = h.presence.activity(other)
        var delayedIdle = try #require(Fixture.parked.last)
        delayedIdle["seq"] = 1
        h.gateway.onEvent?(delayedIdle)
        #expect(h.chat.backgroundRuns[Fixture.conversation] != nil)
        #expect(h.presence.activity(optimistic.id)?.work?.phase == .running)
        for frame in Fixture.parked { h.gateway.onEvent?(receiptForThisSend(frame)) }
        #expect(h.presence.activity(other) == otherBefore)
        let settled = try #require(h.presence.activity(optimistic.id))
        #expect(settled.work?.phase == .complete)
        #expect(settled.steps.compactMap(\.toolID) == Fixture.callIDs)
        #expect(settled.steps.map(\.state) == [.done, .done, .done, .done, .failed, .done, .done, .done])
        #expect(settled.paragraph.isEmpty)
        #expect(settled.title == Fixture.intent)
        #expect(settled.work?.children.values.first == .completed)
        #expect(settled.work?.processes.values.first == .launched)
        #expect(settled.steps.last?.detail == "Background task launched")
        #expect(!settled.steps.contains { $0.detail.contains("checkpoint-host") })

        // Simulate an interrupted write between the initial calls and later events.
        var incomplete = settled
        var work = try #require(incomplete.work)
        work.calls = Array(work.calls.prefix(3))
        work.calls[2].result = nil
        work.calls[2].completionSequence = nil
        work.calls[2].wireVerdict = false
        work.children = [:]
        work.processes = [:]
        work.phase = .running
        work.phaseSequence = nil
        work.project(&incomplete)
        incomplete.work = work
        let data = try JSONEncoder().encode([incomplete])
        let cold = ChatHarness()
        cold.gateway.canonical = true
        cold.chat.runtimeID = Fixture.runtime
        cold.chat.shownID = Fixture.conversation
        cold.presence.activities = PresenceStore.settledAfterRelaunch(try JSONDecoder().decode([ProfileActivity].self, from: data))
        #expect(cold.presence.activity(optimistic.id)?.work?.phase == .unknown)
        let replay = Fixture.replay.map(receiptForThisSend)
        cold.gateway.reply = ["snapshot_required": false, "truncated": false, "replay_epoch": "checkpoint-replay",
                              "events": replay, "processes": Fixture.processRoster]
        try await cold.chat.restoreActivity(snapshot: ["messages": Fixture.history, "running": false, "authority_epoch": 741,
                                                        "execution_generation": 2, "last_sequence": 334, "replay_epoch": "checkpoint-replay"],
                                            conversation: Fixture.conversation, session: Fixture.runtime, attach: 0)
        #expect(cold.gateway.calls.contains { $0.method == "session.events.since" })
        let restored = try #require(cold.presence.activity(optimistic.id))
        #expect(cold.presence.activities.count == 1)
        #expect(restored.steps.compactMap(\.toolID) == Fixture.callIDs)
        #expect(restored.steps.map(\.state) == settled.steps.map(\.state))
        #expect(restored.steps.prefix(3).map(\.id) == settled.steps.prefix(3).map(\.id))
        #expect(restored.work?.phase == .complete)
        #expect(restored.title == Fixture.intent)
        #expect(restored.work?.processes.values.first == .exited)
        #expect(restored.work?.children == settled.work?.children)
        #expect(restored.paragraph.isEmpty)
        cold.presence.reconcileActivityReplay(replay, conversation: Fixture.conversation, session: Fixture.runtime)
        #expect(cold.presence.activity(optimistic.id) == restored)
        h.chat.dropAllBackground()
    }

    @Test func canonicalCompletionBeforeStartAndMissingStartsRemainExact() throws {
        let store = ChatHarness().presence
        func apply(_ frames: [[String: Any]]) {
            for frame in frames {
                store.applyActivity(frame, conversation: Fixture.conversation, session: Fixture.runtime,
                                    canonical: true, preferred: nil)
            }
        }
        func frames(_ seq: Int) -> [[String: Any]] { Fixture.replay.filter { $0["seq"] as? Int == seq } }
        apply(frames(94) + frames(58) + frames(94))
        let before = try #require(store.activities.first)
        #expect(before.work?.calls.count == 2)
        #expect(before.work?.calls.first { $0.id == Fixture.callIDs[4] }?.started == false)
        #expect(before.work?.calls.first { $0.id == Fixture.callIDs[0] }?.result == nil)
        apply(frames(93) + frames(58) + frames(93))
        let after = try #require(store.activities.first)
        #expect(after.work?.calls.count == 2)
        #expect(after.steps.compactMap(\.toolID) == [Fixture.callIDs[0], Fixture.callIDs[4]])
        #expect(after.steps.last?.state == .failed)
        #expect(after.steps.last?.id == before.steps.last?.id)
        #expect(after.steps.first?.state == .current)
    }

    @Test func staleExecutionAndAnotherSessionCannotSettleOptimism() throws {
        let h = ChatHarness()
        let store = h.presence
        let record = store.newActivityWork(conversation: Fixture.conversation, prompt: Fixture.intent,
                                           submission: Fixture.submission, legacy: false)
        _ = store.bindWork(conversation: Fixture.conversation, submission: Fixture.submission, admission: "next-admission")
        let oldStop = try #require(Fixture.parked.last)
        store.applyActivity(oldStop, conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: record)
        #expect(store.activity(record)?.work?.phase == .submitted)
        var start = try #require(Fixture.foreground.first { $0["type"] as? String == "message.start" })
        start["execution_generation"] = 2
        start["admission_id"] = "next-admission"
        start["seq"] = 280
        store.applyActivity(start, conversation: Fixture.conversation, session: "other-session", canonical: true, preferred: record)
        #expect(store.activity(record)?.work?.phase == .submitted)
        store.applyActivity(start, conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        var delayedIdle = oldStop
        delayedIdle["execution_generation"] = 2
        delayedIdle["admission_id"] = "next-admission"
        store.applyActivity(delayedIdle, conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: record)
        store.applyActivity(oldStop, conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: record)
        #expect(store.activity(record)?.work?.phase == .running)
        #expect(store.activity(record)?.title == Fixture.intent)
        #expect(store.activities.count == 1)
    }

    @Test func exactHistoryRepairDoesNotClaimSuccessWithoutConfirmation() throws {
        let h = ChatHarness()
        let store = h.presence
        let id = store.newActivityWork(conversation: Fixture.conversation, prompt: Fixture.intent, submission: "submission", legacy: false)
        store.updateWork(id) { work in
            work.reduce(.callStarted(Fixture.callIDs[0], "Checking disk space"), sequence: 58)
            work.reduce(.ending(.unknown, userRow: nil))
        }
        store.reconcileActivityHistory(Fixture.history, conversation: "other")
        #expect(store.activity(id)?.steps.count == 1)
        store.reconcileActivityHistory(Fixture.history, conversation: Fixture.conversation)
        let restored = try #require(store.activity(id))
        #expect(Set(restored.steps.compactMap(\.toolID)) == Set(Fixture.callIDs))
        #expect(restored.steps.first { $0.toolID == Fixture.callIDs[4] }?.state == .failed)
        #expect(restored.work?.phase == .unknown)
        #expect(restored.paragraph.isEmpty)
        store.reconcileActivityHistory(Fixture.history, conversation: Fixture.conversation)
        #expect(store.activity(id) == restored)
    }

    @Test func pauseAndParentCompletionDoNotSettleIndependentWork() {
        var work = ActivityWork()
        work.reduce(.start, sequence: 2)
        work.reduce(.callStarted("launch", "Running a command"), sequence: 3)
        work.reduce(.callFinished("launch", "Running a command", .init(verdict: .succeeded, exitCode: 0, processID: "process"), wire: true), sequence: 4)
        work.reduce(.child("child", .running), sequence: 5)
        work.reduce(.ending(.paused, userRow: nil), sequence: 6)
        var disconnected = work
        disconnected.reduce(.disconnected)
        #expect(disconnected.phase == .paused)
        #expect(disconnected.children["child"] == .unknown)
        #expect(disconnected.processes["process"] == .unknown)
        work.reduce(.ending(.complete, userRow: nil), sequence: 7)
        #expect(work.calls.first?.result?.verdict == .succeeded)
        #expect(work.processes["process"] == .launched)
        #expect(work.children["child"] == .running)
        work.reduce(.process("process", .failed))
        work.reduce(.child("child", .completed))
        #expect(work.phase == .complete)
        #expect(work.processes["process"] == .failed)
        #expect(work.calls.first?.result?.verdict == .succeeded)
    }
    @Test func lateReceiptJoinsOriginalIntentAndKeepsCallIdentity() throws {
        let h = ChatHarness()
        let store = h.presence
        let local = store.newActivityWork(conversation: Fixture.conversation, prompt: Fixture.intent,
                                          submission: Fixture.submission, legacy: false)
        for frame in Fixture.foreground {
            store.applyActivity(frame, conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: local)
        }
        #expect(store.activities.count == 2)
        #expect(store.activity(local)?.work?.phase == .submitted)
        let observed = try #require(store.activities.first { $0.id != local })
        let bound = store.bindWork(conversation: Fixture.conversation, submission: Fixture.submission, admission: "checkpoint-admission")
        #expect(bound == local)
        #expect(store.activities.count == 1)
        #expect(store.activity(local)?.steps == observed.steps)
        #expect(store.activity(local)?.title == Fixture.intent)
    }

    @Test func recognizedChildFinishesAfterTheParentAndCannotCrossConversations() throws {
        let h = ChatHarness()
        let store = h.presence
        let id = store.newActivityWork(conversation: Fixture.conversation, prompt: Fixture.intent, submission: Fixture.submission, legacy: false)
        _ = store.bindWork(conversation: Fixture.conversation, submission: Fixture.submission, admission: "checkpoint-admission")
        for seq in [2, 141, 276] {
            let frame = try #require(Fixture.replay.first { $0["seq"] as? Int == seq })
            store.applyActivity(frame, conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        }
        var completion = try #require(Fixture.parked.first { $0["seq"] as? Int == 176 })
        for key in ["authority_epoch", "execution_generation", "admission_id"] { completion[key] = nil }
        completion["seq"] = 335
        store.applyActivity(completion, conversation: "other-conversation", session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activity(id)?.work?.children.values.first == .running)
        store.applyActivity(completion, conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.count == 1)
        #expect(store.activity(id)?.work?.children.values.first == .completed)
        #expect(store.activity(id)?.work?.phase == .complete)
    }

    @Test func olderActivityIsRepairedFromHistoryWhenReplayHasAGap() async throws {
        let cold = ChatHarness()
        cold.gateway.canonical = true
        cold.chat.shownID = Fixture.conversation
        cold.chat.runtimeID = Fixture.runtime
        let legacy = ProfileActivity(kind: .task, title: Fixture.intent, summary: "Thinking", paragraph: "Duplicate answer",
                                     steps: [ProfileStep(toolID: Fixture.callIDs[0], title: "Raw data", detail: "{raw}", state: .done)],
                                     conversation: Fixture.conversation)
        cold.presence.activities = PresenceStore.settledAfterRelaunch([legacy])
        #expect(cold.presence.activity(legacy.id)?.steps.first?.state == .pending)
        #expect(cold.presence.activity(legacy.id)?.paragraph.isEmpty == true)
        cold.gateway.reply = ["snapshot_required": true, "truncated": true, "replay_epoch": "checkpoint-replay"]
        try await cold.chat.restoreActivity(snapshot: ["messages": Fixture.history, "running": false, "authority_epoch": 741,
                                                        "execution_generation": 2, "last_sequence": 334, "replay_epoch": "checkpoint-replay"],
                                            conversation: Fixture.conversation, session: Fixture.runtime, attach: 0)
        let repaired = try #require(cold.presence.activity(legacy.id))
        #expect(cold.gateway.calls.contains { $0.method == "session.events.since" })
        #expect(repaired.work?.phase == .unknown)
        #expect(repaired.steps.compactMap(\.toolID) == Fixture.callIDs)
        #expect(repaired.steps.first { $0.toolID == Fixture.callIDs[4] }?.state == .failed)
        #expect(repaired.steps.first?.id == legacy.steps.first?.id)
        #expect(repaired.paragraph.isEmpty)
    }

    @Test func projectedActivityNamesTheOutcomeRatherThanEchoingThePrompt() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "narration", prompt: "Activity checkpoint two: check system status. Use exactly eight separate parent tools.", submission: nil, legacy: true)
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("disk", "Checking disk space"), sequence: 10)
            work.reduce(.callFinished("disk", "Checking disk space", .init(verdict: .succeeded, exitCode: 0), wire: true), sequence: 11)
            work.reduce(.callStarted("failed", "Running a command"), sequence: 12)
            work.reduce(.callFinished("failed", "Running a command", .init(verdict: .failed, exitCode: 1), wire: true), sequence: 13)
            work.reduce(.callStarted("unconfirmed", "Reading"), sequence: 14)
            work.reduce(.ending(.complete, userRow: nil), sequence: 15)
        }
        let activity = try #require(h.presence.activity(id))
        #expect(activity.title == "Check system status")
        #expect(activity.summary.contains("Checked disk space"))
        #expect(activity.summary.contains("1 failed"))
        #expect(activity.summary.contains("1 unconfirmed"))
        #expect(activity.steps[1].detail == "Command failed (exit code 1)")
        #expect(activity.paragraph.isEmpty)
    }

    @Test func workNarrationUsesMeaningfulFallbackTitles() {
        #expect(WorkNarration.fallbackTitle("Activity checkpoint two: check system status. Use exactly eight separate parent tool calls.") == "Check system status")
        #expect(WorkNarration.fallbackTitle("please review the calendar events") == "Review the calendar events")
        #expect(WorkNarration.fallbackTitle("   ") == nil)
        #expect(WorkNarration.acceptTitle("Build succeeded") == nil)
        #expect(WorkNarration.acceptTitle("Check system status") == "Check system status")
        // A generated title is a label, not a sentence.
        #expect(WorkNarration.acceptTitle("Documentation review.") == "Documentation review")
        #expect(WorkNarration.acceptTitle("Fix the bug!") == "Fix the bug")
    }

    @Test func liveOperationDoesNotResurrectACompletedCall() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "live-operation", prompt: "Review the repository", submission: nil, legacy: true)
        let reading = ActivityWork.operation(name: "search_files", args: ["query": "TODO"])
        let building = ActivityWork.operation(name: "terminal", args: ["command": "xcodebuild build"])
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("old", "Checking test results", operation: reading), sequence: 1)
            work.reduce(.callFinished("old", "Checking test results",
                                     .init(verdict: .succeeded, exitCode: 0), wire: true, operation: reading), sequence: 2)
            work.reduce(.callStarted("new", "Looking through records", operation: building), sequence: 3)
        }
        #expect(try #require(h.presence.activity(id))?.work?.liveOperation == "Looking through records")
        h.presence.updateWork(id) { work in
            work.reduce(.callFinished("new", "Looking through records",
                                     .init(verdict: .succeeded, exitCode: 0), wire: true, operation: building), sequence: 4)
        }
        #expect(h.presence.activity(id)?.work?.liveOperation == nil)
        #expect(h.presence.activity(id)?.work?.orderedCalls.first?.result != nil)
    }

    @Test func completionSummaryAndStepDetailsUseRecordedOutcomes() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "summary", prompt: "Check system status", submission: nil, legacy: true)
        let disk = ActivityWork.operation(name: "terminal", args: ["command": "df -h"])
        let failed = ActivityWork.operation(name: "terminal", args: ["command": "false"])
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("disk", "Checking disk space", operation: disk), sequence: 1)
            work.reduce(.callFinished("disk", "Checking disk space",
                                     .init(verdict: .succeeded, exitCode: 0), wire: true, operation: disk), sequence: 2)
            work.reduce(.callStarted("failed", "Running a command", operation: failed), sequence: 3)
            work.reduce(.callFinished("failed", "Running a command",
                                     .init(verdict: .failed, exitCode: 2), wire: true, operation: failed), sequence: 4)
            work.reduce(.callStarted("search", "Searching", operation: .init(kind: .search, label: "Searching", specific: true)), sequence: 5)
            work.reduce(.callFinished("search", "Searching",
                                     .init(verdict: .succeeded, exitCode: 0, returnedMatches: 0), wire: true,
                                     operation: .init(kind: .search, label: "Searching", specific: true)), sequence: 6)
            work.reduce(.ending(.complete, userRow: nil), sequence: 7)
        }
        let activity = try #require(h.presence.activity(id))
        #expect(activity.title == "Check system status")
        #expect(activity.summary == "Checked disk space · No matches returned · 1 failed")
        #expect(activity.steps.first?.detail == "Checked disk space")
        #expect(activity.steps.first?.title == "Checked disk space")
        #expect(activity.steps.last?.detail == "No matches returned")
        #expect(activity.work?.retrospective == "I checked disk space and ran a search that returned no matches. One step failed.")
    }

    @Test func activityDetailUsesOnlyTypedEvidenceForTheSelectedStep() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "detail", prompt: "Check the project", submission: nil, legacy: true)
        let read = ActivityWork.operation(name: "read_file", args: ["path": "/private/workspace/GOAL.md"])
        let search = ActivityWork.operation(name: "search_files", args: ["pattern": "Swift files"])
        h.presence.updateWork(id) { work in
            work.reduce(.planUpdated([.init(content: "UNRUN OBJECTIVE", status: "completed")]), sequence: 1)
            work.reduce(.callStarted("read", read.label, operation: read), sequence: 2)
            work.reduce(.callFinished("read", read.label, .decode([
                "name": "read_file", "is_error": false, "duration_s": 0.047,
                "summary": "PRIVATE HOST SUMMARY", "result": ["content": "PRIVATE OUTPUT"]
            ]), wire: true, operation: read), sequence: 3)
            work.reduce(.callStarted("search", search.label, operation: search), sequence: 4)
        }
        let live = try #require(h.presence.activity(id))
        #expect(live.work?.retrospective == nil)
        h.presence.updateWork(id) { $0.reduce(.ending(.interrupted, userRow: nil), sequence: 5) }
        let settled = try #require(h.presence.activity(id))
        let saved = try JSONDecoder().decode(ProfileActivity.self, from: JSONEncoder().encode(settled))
        let work = try #require(saved.work)
        #expect(work.retrospective == "I read GOAL.md. The run stopped before every step was confirmed.")
        let readStep = try #require(saved.steps.first)
        let searchStep = try #require(saved.steps.last)
        #expect(work.stepExplanation(readStep.id) == ["Opened GOAL.md for reading.", "The read completed in 47 ms."])
        #expect(work.stepExplanation(searchStep.id) == ["Attempted to search for Swift files.", "No outcome was confirmed for this step."])
        #expect(work.stepExplanation(UUID()) == nil)
        #expect(work.plan?.first?.content == "UNRUN OBJECTIVE")
    }

    @Test func aDifferentExecutionDoesNotInheritATitle() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "title-isolation", prompt: "Check system status", submission: nil, legacy: true)
        h.presence.updateWork(id) { $0.narratedTitle = "Check system status" }
        h.presence.updateWork(id) { $0.merge(ActivityWork(submission: "other", intent: "Other task")) }
        #expect(h.presence.activity(id)?.work?.narratedTitle == nil)
    }

    @Test func workNarrationAcceptsOnlyLabelLikeOutput() async {
        struct Fixed: WorkNarrationWriter {
            let text: String?
            func write(_ request: WorkNarration.Request) async -> String? { text }
        }
        let title = Fixed(text: "Check system status")
        #expect(await WorkNarration.write(.init(purpose: .title, intent: "Check system status", operation: nil, kind: nil),
                                         using: title) == "Check system status")
        let operation = Fixed(text: "Checking disk space")
        #expect(await WorkNarration.write(.init(purpose: .operation, intent: "Check system status",
                                               operation: "Working on the task", kind: "command",
                                               evidence: ["disk", "space"]),
                                         using: operation) == "Checking disk space")
        #expect(await WorkNarration.write(.init(purpose: .title, intent: "Check system status", operation: nil, kind: nil),
                                         using: Fixed(text: "Build succeeded")) == nil)
        #expect(await WorkNarration.write(.init(purpose: .operation, intent: "Check system status",
                                               operation: "Working on the task", kind: "command"),
                                         using: Fixed(text: "Build succeeded")) == nil)
    }

    @Test func confirmsOnlyAnExplicitResultWhenTheCanonicalPayloadIsOpaque() {
        #expect(ActivityWork.Result.decode(["result": "not JSON", "is_error": true]).verdict == .failed)
        #expect(ActivityWork.Result.decode(["result": "not JSON", "is_error": false]).verdict == .succeeded)
        #expect(ActivityWork.Result.decode(["result": "not JSON"]).verdict == .unknown)
        #expect(ActivityWork.Result.decode(["result": #"{"exit_code":0}"#, "is_error": true]).summary == "Failed")
        #expect(ActivityWork.callID(["tool_id": "same", "tool_call_id": "same"]) == "same")
        #expect(ActivityWork.callID(["tool_id": "one", "tool_call_id": "another"]) == nil)
    }
    @Test func aFinishedParentCanStillParkItsLiveBackgroundProcess() async throws {
        let h = ChatHarness()
        h.gateway.canonical = true
        h.gateway.reply = ["admission_id": "checkpoint-admission"]
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        #expect(await h.chat.submit(text: Fixture.intent, attachments: []))
        let id = try #require(h.presence.activities.first?.id)
        for frame in Fixture.foreground + Fixture.parked { h.chat.handleEvent(frame) }
        #expect(!h.chat.isStreaming)
        #expect(h.presence.activity(id)?.work?.phase == .complete)
        #expect(h.presence.activity(id)?.work?.processes.values.first == .launched)
        h.chat.parkRunIfRunning()
        #expect(h.chat.backgroundRuns[Fixture.conversation]?.finished == .completed)
        h.chat.dropAllBackground()
    }

    @Test func legacyRecordsDecodeWithoutCheckpointThreeCallFields() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "legacy", prompt: "Check system status", submission: nil, legacy: true)
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("disk", "Checking disk space"), sequence: 1)
            work.reduce(.callFinished("disk", "Checking disk space", .init(verdict: .succeeded, exitCode: 0), wire: true), sequence: 2)
        }
        let entry = try #require(h.presence.activity(id))
        let data = try JSONEncoder().encode([entry])
        // Strip every field checkpoint 3 added to a call, the way a
        // checkpoint-2 file on disk actually looks.
        var root = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        var activity = try #require(root[0]["work"] as? [String: Any])
        var calls = try #require(activity["calls"] as? [[String: Any]])
        for index in calls.indices {
            calls[index].removeValue(forKey: "specific")
            calls[index].removeValue(forKey: "operationKind")
            calls[index].removeValue(forKey: "narrated")
        }
        activity["calls"] = calls
        root[0]["work"] = activity
        let legacyData = try JSONSerialization.data(withJSONObject: root)
        let decoded = try JSONDecoder().decode([ProfileActivity].self, from: legacyData)
        #expect(decoded.first?.work?.calls.first?.specific == false)
        #expect(decoded.first?.work?.calls.first?.evidence == [])
        #expect(decoded.first?.work?.calls.first?.result?.verdict == .succeeded)
        // And the repaired record still round-trips through the current format.
        let again = try JSONDecoder().decode([ProfileActivity].self, from: try JSONEncoder().encode(decoded))
        #expect(again == decoded)
    }

    @Test func narrationRelevanceGateRejectsFluentButIrrelevantPhrases() async {
        struct Fixed: WorkNarrationWriter {
            let text: String?
            func write(_ request: WorkNarration.Request) async -> String? { text }
        }
        #expect(await WorkNarration.write(.init(purpose: .operation, intent: "Check system status",
                                                operation: "Running a command", kind: "command"),
                                          using: Fixed(text: "Watering the office plants")) == nil)
        #expect(await WorkNarration.write(.init(purpose: .title, intent: "Check system status",
                                                operation: nil, kind: nil),
                                          using: Fixed(text: "Quarterly marketing review")) == nil)
        // The overall task cannot ground an operation phrase: matching the
        // intent's words says nothing about what this operation is doing.
        #expect(await WorkNarration.write(.init(purpose: .operation, intent: "Check system status",
                                                operation: "Working on the task", kind: "other"),
                                          using: Fixed(text: "Reviewing the system status")) == nil)
        // Earlier steps cannot ground it either.
        #expect(await WorkNarration.write(.init(purpose: .operation, intent: "Tidy the project",
                                                operation: "Searching", kind: "search",
                                                context: ["Checking disk space"]),
                                          using: Fixed(text: "Searching the disk records")) == nil)
        // The operation's own evidence — the object from its arguments —
        // is what grounds a phrase.
        #expect(await WorkNarration.write(.init(purpose: .operation, intent: "Tidy the project",
                                                operation: "Searching", kind: "search",
                                                evidence: ["todo", "fixme"]),
                                          using: Fixed(text: "Searching for TODO markers")) == "Searching for TODO markers")
    }

    @MainActor
    final class StubNarrationWriter: WorkNarrationWriter {
        var operationText: String?
        var delay: Duration = .zero
        func write(_ request: WorkNarration.Request) async -> String? {
            if delay != .zero { try? await Task.sleep(for: delay) }
            return request.purpose == .operation ? operationText : nil
        }
    }

    @Test func livePillFollowsTheWorkRecordAndNeverResurrectsAFinishedCall() async throws {
        let stub = StubNarrationWriter()
        stub.operationText = "Searching system status"
        let h = ChatHarness()
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        h.chat.workNarration = stub
        #expect(await h.chat.submit(text: "Check system status", attachments: []))
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "pill-turn"]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "s1", "tool_call_id": "s1",
                                                              "name": "search_files", "args": ["pattern": "system status|health"]]])
        var pill: String?
        for _ in 0..<150 {
            if h.presence.liveStep == "Searching system status" { pill = h.presence.liveStep; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(pill == "Searching system status")
        let entry = try #require(h.presence.activities.first)
        #expect(entry.work?.calls.first { $0.id == "s1" }?.narrated == "Searching system status")
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": "s1", "tool_call_id": "s1",
                                                                  "name": "search_files", "is_error": false,
                                                                  "result": "{\"exit_code\":0}"]])
        // The finished call's phrase stays on its record, but the pill must
        // not bring it back while the turn thinks between calls.
        var resurrected = true
        for _ in 0..<150 {
            if h.presence.liveStep != "Searching system status" { resurrected = false; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!resurrected)
        #expect(h.presence.activity(entry.id)?.work?.calls.first { $0.id == "s1" }?.narrated == "Searching system status")
        // A later ambiguous call narrates in its own words, not the old ones.
        stub.operationText = "Searching system logs"
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "s2", "tool_call_id": "s2",
                                                              "name": "search_files", "args": ["pattern": "system logs|errors"]]])
        var second: String?
        for _ in 0..<150 {
            if h.presence.liveStep == "Searching system logs" { second = h.presence.liveStep; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(second == "Searching system logs")
    }

    @Test func delayedNarrationNeverLandsOnACompletedCall() async throws {
        let stub = StubNarrationWriter()
        stub.operationText = "Fetching the system status"
        stub.delay = .milliseconds(300)
        let h = ChatHarness()
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        h.chat.workNarration = stub
        #expect(await h.chat.submit(text: "Check system status", attachments: []))
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "slow-turn"]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "w1", "tool_call_id": "w1",
                                                              "name": "web_fetch", "args": ["url": "status"]]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": "w1", "tool_call_id": "w1",
                                                                  "name": "web_fetch", "is_error": false,
                                                                  "result": "{\"exit_code\":0}"]])
        try await Task.sleep(for: .milliseconds(700))
        let entry = try #require(h.presence.activities.first)
        #expect(entry.work?.calls.first { $0.id == "w1" }?.narrated == nil)
        #expect(entry.work?.calls.first { $0.id == "w1" }?.result?.verdict == .succeeded)
    }

    @Test func parkedConversationReceivesOperationNarration() async throws {
        let stub = StubNarrationWriter()
        stub.operationText = "Searching the system status"
        let h = ChatHarness()
        h.gateway.canonical = true
        h.gateway.reply = ["admission_id": "checkpoint-admission"]
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        h.chat.workNarration = stub
        #expect(await h.chat.submit(text: Fixture.intent, attachments: []))
        let entryID = try #require(h.presence.activities.first?.id)
        for frame in Fixture.foreground { h.chat.handleEvent(frame) }
        h.chat.parkRunIfRunning()
        try #require(h.chat.backgroundRuns[Fixture.conversation] != nil)
        h.chat.shownID = "other-conversation"
        h.chat.runtimeID = "other-session"
        h.gateway.onEvent?(Fixture.parked[0])
        var synthetic = try #require(Fixture.parked.first { $0["seq"] as? Int == 85 })
        synthetic["seq"] = 90
        var payload = try #require(synthetic["payload"] as? [String: Any])
        payload["tool_id"] = "parked-search"
        payload["tool_call_id"] = "parked-search"
        payload["name"] = "search_files"
        payload["args"] = ["pattern": "system status|health"]
        synthetic["payload"] = payload
        h.gateway.onEvent?(synthetic)
        var narrated: String?
        for _ in 0..<150 {
            narrated = h.presence.activity(entryID)?.work?.calls.first { $0.id == "parked-search" }?.narrated
            if narrated != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(narrated == "Searching the system status")
        h.chat.dropAllBackground()
    }

    @Test func operationLabelsComeFromTheOperationsOwnEvidence() {
        let read = ActivityWork.operation(name: "read_file",
                                          args: ["path": "/Users/someone/Developer/docs/activity-notes.md"])
        #expect(read.label == "Reading activity-notes.md")
        #expect(read.specific)
        #expect(read.evidence.contains("activity") && read.evidence.contains("notes"))

        // A file name too long and digit-bearing to be a label (it reads
        // as an opaque identifier to the sanitizer) still grounds the
        // operation as evidence; the label simply stays generic.
        let longRead = ActivityWork.operation(name: "read_file",
                                              args: ["path": "/Users/someone/Developer/docs/activity-checkpoint-2.md"])
        #expect(longRead.label == "Reading")
        #expect(!longRead.specific)
        #expect(longRead.evidence.contains("activity") && longRead.evidence.contains("checkpoint"))

        let search = ActivityWork.operation(name: "search_files",
                                            args: ["pattern": "TODO", "path": "/Users/someone/Developer"])
        #expect(search.label == "Searching for TODO")
        #expect(search.specific)

        // A pattern that cannot be a label still grounds narration.
        let regex = ActivityWork.operation(name: "search_files", args: ["pattern": "TODO|FIXME"])
        #expect(regex.label == "Searching")
        #expect(!regex.specific)
        #expect(regex.evidence.contains("todo") && regex.evidence.contains("fixme"))

        // A wait is described as waiting, from the command's own verb —
        // the same classification every other program gets, not a
        // special case and never a guess from the task.
        let wait = ActivityWork.operation(name: "terminal", args: ["command": "sleep 20 && echo waited"])
        #expect(wait.label == "Waiting 20 seconds")
        #expect(wait.specific)

        // An unrecognized program is still named from the command's own
        // first token: the operation is specific, and the program is its
        // only evidence. No shell text is mined beyond that token.
        let generic = ActivityWork.operation(name: "terminal", args: ["command": "frobnicate --now"])
        #expect(generic.label == "Running frobnicate")
        #expect(generic.specific)
        #expect(generic.evidence == ["frobnicate"])
    }

    @Test func aWaitAndAnEvidencelessCommandGetNoNarration() async throws {
        let stub = StubNarrationWriter()
        stub.operationText = "Analyzing repository updates"
        let h = ChatHarness()
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        h.chat.workNarration = stub
        #expect(await h.chat.submit(text: "Review the repository, then wait", attachments: []))
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "wait-turn"]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "wait1", "tool_call_id": "wait1",
                                                              "name": "terminal",
                                                              "args": ["command": "sleep 20 && echo waited"]]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "bare1", "tool_call_id": "bare1",
                                                              "name": "terminal",
                                                              "args": ["command": "frobnicate --now"]]])
        try await Task.sleep(for: .milliseconds(400))
        let entry = try #require(h.presence.activities.first)
        let wait = try #require(entry.work?.calls.first { $0.id == "wait1" })
        #expect(wait.title == "Waiting 20 seconds")
        #expect(wait.narrated == nil)
        let bare = try #require(entry.work?.calls.first { $0.id == "bare1" })
        // The program is named from the command's own first token, so the
        // step says what ran; the operation still carries no narration.
        #expect(bare.title == "Running frobnicate")
        #expect(bare.narrated == nil)
    }

    @Test func completionSummaryNamesEachAccomplishmentOnce() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "summary-dedup", prompt: "Review the repository",
                                            submission: nil, legacy: true)
        let review = ActivityWork.operation(name: "terminal", args: ["command": "git log -5"])
        let search = ActivityWork.operation(name: "search_files", args: ["pattern": "TODO"])
        let generic = ActivityWork.operation(name: "terminal", args: ["command": "frobnicate --now"])
        let read = ActivityWork.operation(name: "read_file", args: [:])
        let failed = ActivityWork.operation(name: "terminal", args: ["command": "false"])
        h.presence.updateWork(id) { work in
            var sequence = 0
            func run(_ callID: String, _ operation: ActivityWork.Operation, _ result: ActivityWork.Result) {
                sequence += 1
                work.reduce(.callStarted(callID, operation.label, operation: operation), sequence: sequence)
                sequence += 1
                work.reduce(.callFinished(callID, operation.label, result, wire: true, operation: operation), sequence: sequence)
            }
            for index in 1...4 { run("review\(index)", review, .init(verdict: .succeeded, exitCode: 0)) }
            run("search", search, .init(verdict: .succeeded, exitCode: 0))
            run("generic", generic, .init(verdict: .succeeded, exitCode: 0))
            run("read", read, .init(verdict: .succeeded, exitCode: 0))
            run("failed", failed, .init(verdict: .failed, exitCode: 1))
            work.reduce(.ending(.complete, userRow: nil), sequence: sequence + 1)
        }
        let activity = try #require(h.presence.activity(id))
        // Named phrases stand for one call each; the other three review
        // calls and the two generic ones fall into the single remainder,
        // so named + remainder still accounts for all 7 successes.
        #expect(activity.summary == "Reviewed repository changes · Searched for TODO · 5 more completed · 1 failed")
    }

    @Test func completionSummaryAccountsForEverySuccess() throws {
        // The accomplishment profile of the first physical acceptance
        // record: 4 reviews and 1 project search named, 16 generic
        // successes, 2 failures — 21 successes in total, and the summary
        // must account for all of them.
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "summary-arithmetic", prompt: "Review the repository",
                                            submission: nil, legacy: true)
        let review = ActivityWork.operation(name: "terminal", args: ["command": "git log -5"])
        let projectSearch = ActivityWork.operation(name: "terminal", args: ["command": "grep -r TODO ."])
        let generic = ActivityWork.operation(name: "terminal", args: ["command": "frobnicate --now"])
        let failed = ActivityWork.operation(name: "terminal", args: ["command": "false"])
        h.presence.updateWork(id) { work in
            var sequence = 0
            func run(_ callID: String, _ operation: ActivityWork.Operation, _ result: ActivityWork.Result) {
                sequence += 1
                work.reduce(.callStarted(callID, operation.label, operation: operation), sequence: sequence)
                sequence += 1
                work.reduce(.callFinished(callID, operation.label, result, wire: true, operation: operation), sequence: sequence)
            }
            for index in 1...4 { run("review\(index)", review, .init(verdict: .succeeded, exitCode: 0)) }
            run("project-search", projectSearch, .init(verdict: .succeeded, exitCode: 0))
            for index in 1...16 { run("generic\(index)", generic, .init(verdict: .succeeded, exitCode: 0)) }
            for index in 1...2 { run("failed\(index)", failed, .init(verdict: .failed, exitCode: 1)) }
            work.reduce(.ending(.complete, userRow: nil), sequence: sequence + 1)
        }
        let activity = try #require(h.presence.activity(id))
        #expect(activity.summary == "Reviewed repository changes · Searched the project · 19 more completed · 2 failed")
    }

    @Test func completedStepsAreTitledByTheirAccomplishment() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "step-titles", prompt: "Read a file",
                                            submission: nil, legacy: true)
        let read = ActivityWork.operation(name: "read_file",
                                          args: ["path": "/Users/someone/Documents/Vault/Life/Now.md"])
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("read", read.label, operation: read), sequence: 1)
        }
        var activity = try #require(h.presence.activity(id))
        #expect(activity.steps.first?.title == "Reading Now.md")
        h.presence.updateWork(id) { work in
            work.reduce(.callFinished("read", read.label, .init(verdict: .succeeded), wire: true, operation: read),
                        sequence: 2)
            work.reduce(.ending(.complete, userRow: nil), sequence: 3)
        }
        activity = try #require(h.presence.activity(id))
        #expect(activity.steps.first?.title == "Read Now.md")
    }

    @Test func todoListResultBecomesTheRecordsStatedPlan() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "plan", prompt: "Tidy the project",
                                            submission: nil, legacy: true)
        let todo = ActivityWork.operation(name: "todo_list", args: [:])
        #expect(todo.label == "Updating the plan")
        #expect(todo.specific)
        let result = ActivityWork.Result.decode(
            ["name": "todo_list",
             "result": "{\"exit_code\":0,\"todos\":[{\"id\":\"1\",\"content\":\"Audit the narration code\",\"status\":\"completed\"},{\"id\":\"2\",\"content\":\"Rebuild the Activity page\",\"status\":\"in_progress\"},{\"id\":\"3\",\"content\":\"Ship the candidate\",\"status\":\"pending\"}]}"])
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("plan", todo.label, operation: todo), sequence: 1)
            work.reduce(.callFinished("plan", todo.label, result, wire: true, operation: todo), sequence: 2)
            work.reduce(.ending(.complete, userRow: nil), sequence: 3)
        }
        let activity = try #require(h.presence.activity(id))
        #expect(activity.work?.plan?.count == 3)
        #expect(activity.work?.currentPhase == "Rebuild the Activity page")
        // The plan is stated intent, and the planning operation is
        // hidden from presentation only (checkpoint 4 safeguards):
        // its record is kept, but it is not a visible step, its items
        // are not accomplishments, and it does not enter the counts.
        #expect(activity.work?.calls.count == 1)
        #expect(activity.steps.isEmpty)
        #expect(activity.summary == "Finished")
    }

    @Test func pillShowsCompactObjectiveBetweenSpecificOperations() async throws {
        let h = ChatHarness()
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        #expect(await h.chat.submit(text: "Rebuild the Activity page in steps", attachments: []))
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "phase-turn"]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "p1", "tool_call_id": "p1",
                                                              "name": "todo_list", "args": [String: String]()]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": "p1", "tool_call_id": "p1",
                                                                  "name": "todo_list", "is_error": false,
                                                                  "result": "{\"todos\":[{\"id\":\"1\",\"content\":\"Rebuild the Activity page\",\"status\":\"in_progress\"},{\"id\":\"2\",\"content\":\"Ship the candidate\",\"status\":\"pending\"}]}"]])
        #expect(h.presence.activities.first?.work?.currentPhase == "Rebuild the Activity page")
        #expect(h.presence.activities.count == 1)
        var midPill: String?
        for _ in 0..<100 {
            midPill = h.presence.liveStep
            if midPill == "Updating Activity" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(midPill == "Updating Activity")
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "r1", "tool_call_id": "r1",
                                                              "name": "read_file", "args": ["path": "/Users/someone/Developer/Hermes/Profile.swift"]]])
        var pill: String?
        for _ in 0..<150 {
            pill = h.presence.liveStep
            if pill == "Reading Profile.swift" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(pill == "Reading Profile.swift")
    }

    @Test func aFinishedCallCanBeRetitledFromItsOutcome() async throws {
        let stub = StubNarrationWriter()
        stub.operationText = "Found the system status entries"
        let h = ChatHarness()
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        h.chat.workNarration = stub
        #expect(await h.chat.submit(text: "Check system status", attachments: []))
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "retro-turn"]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "s1", "tool_call_id": "s1",
                                                              "name": "search_files", "args": ["pattern": "system status|health"]]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": "s1", "tool_call_id": "s1",
                                                                  "name": "search_files", "is_error": false,
                                                                  "result": "{\"total_count\":2}"]])
        let finished = h.presence.activities.first?.work?.calls.first { $0.id == "s1" }
        #expect(finished?.result?.verdict == .succeeded)
        #expect(finished?.specific == false)
        #expect(finished?.evidence.isEmpty == false)
        #expect(finished?.narrated == nil)
        #expect(h.presence.activities.first?.work?.intent != nil)
        var title: String?
        for _ in 0..<150 {
            title = h.presence.activities.first?.work?.calls.first { $0.id == "s1" }?.narrated
            if title != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(title == "Found the system status entries")
        #expect(h.presence.activities.first?.steps.first?.title == "Found the system status entries")
    }

    @Test func retrospectiveNarrationMustAgreeWithTheOutcome() async {
        struct Fixed: WorkNarrationWriter {
            let text: String?
            func write(_ request: WorkNarration.Request) async -> String? { text }
        }
        let request = WorkNarration.Request(purpose: .operation, intent: "Copy the narration files",
                                            operation: "Running a command", kind: "command",
                                            evidence: ["narration", "files"],
                                            outcome: "failed, exit code 1", retrospective: true)
        #expect(await WorkNarration.write(request, using: Fixed(text: "Copied the narration files")) == nil)
        #expect(await WorkNarration.write(request, using: Fixed(text: "Narration file copy failed")) == "Narration file copy failed")
    }

    @Test func searchResultCountComesFromTheHostsTotalCount() {
        let counted = ActivityWork.Result.decode(["name": "search_files",
                                                  "result": "{\"total_count\":51,\"matches_text\":\"x\"}"])
        #expect(counted.returnedMatches == 51)
        let listed = ActivityWork.Result.decode(["name": "search_files",
                                                 "result": "{\"matches\":[1,2,3]}"])
        #expect(listed.returnedMatches == 3)
        let other = ActivityWork.Result.decode(["name": "read_file",
                                                "result": "{\"total_count\":51}"])
        #expect(other.returnedMatches == nil)
    }

    // MARK: - todo.updated events feed the work record's plan

    private func canonicalFrame(_ seq: Int, _ type: String, _ payload: [String: Any], generation: Int = 1,
                                 authority: Int = 741) -> [String: Any] {
        ["type": type, "seq": seq, "session_id": Fixture.runtime,
         "authority_epoch": authority, "execution_generation": generation,
         "admission_id": generation == 1 ? "checkpoint-admission" : "gen2-admission",
         "payload": payload]
    }

    private func todoPayload(_ items: [(String, String)]) -> [String: Any] {
        ["todos": items.map { ["content": $0.0, "activeForm": $0.0, "status": $0.1] }]
    }

    @Test func todoUpdatedEventLandsOnTheMatchingRecord() throws {
        let store = ChatHarness().presence
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "plan-turn"]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(5, "todo.updated", todoPayload([("Audit the code", "completed"),
                                                                            ("Rebuild the page", "in_progress"),
                                                                            ("Ship it", "pending")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        var activity = try #require(store.activities.first)
        #expect(activity.work?.plan?.count == 3)
        #expect(activity.work?.currentPhase == "Rebuild the page")
        // A snapshot whose items are all settled keeps the retained
        // plan; it simply has no in-progress phase any more.
        store.applyActivity(canonicalFrame(8, "todo.updated", todoPayload([("Audit the code", "completed"),
                                                                            ("Rebuild the page", "completed"),
                                                                            ("Ship it", "completed")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        activity = try #require(store.activities.first)
        #expect(activity.work?.plan?.count == 3)
        #expect(activity.work?.currentPhase == nil)
    }

    @Test func todoUpdatedEmptySnapshotClearsThePhaseButKeepsThePlan() throws {
        let store = ChatHarness().presence
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "plan-turn"]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(5, "todo.updated", todoPayload([("Rebuild the page", "in_progress")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first?.work?.currentPhase == "Rebuild the page")
        store.applyActivity(canonicalFrame(6, "todo.updated", ["todos": [[String: Any]]()]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        let activity = try #require(store.activities.first)
        #expect(activity.work?.currentPhase == nil)
        #expect(activity.work?.plan?.count == 1)
    }

    @Test func todoUpdatedIsMonotonicAcrossBothPlanSources() throws {
        let store = ChatHarness().presence
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "plan-turn"]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(10, "todo.updated", todoPayload([("Newer phase", "in_progress")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        // An older todo.updated snapshot cannot overwrite the newer one.
        store.applyActivity(canonicalFrame(7, "todo.updated", todoPayload([("Older phase", "in_progress")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first?.work?.currentPhase == "Newer phase")
        // Neither can an older todo_list result, arriving late: both
        // sources reduce into the one canonical plan.
        store.applyActivity(canonicalFrame(9, "tool.complete",
                                           ["tool_id": "plan1", "tool_call_id": "plan1", "name": "todo_list", "is_error": false,
                                            "result": "{\"todos\":[{\"content\":\"Stale phase\",\"status\":\"in_progress\"}]}"]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first?.work?.currentPhase == "Newer phase")
        // A genuinely newer todo_list result still wins.
        store.applyActivity(canonicalFrame(12, "tool.complete",
                                           ["tool_id": "plan2", "tool_call_id": "plan2", "name": "todo_list", "is_error": false,
                                            "result": "{\"todos\":[{\"content\":\"Fresh phase\",\"status\":\"in_progress\"}]}"]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first?.work?.currentPhase == "Fresh phase")
    }

    @Test func todoUpdatedAfterTheEndIsIgnored() throws {
        let store = ChatHarness().presence
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "plan-turn"]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(5, "todo.updated", todoPayload([("Rebuild the page", "in_progress")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(9, "message.complete", ["status": "complete", "text": "Done."]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first?.work?.phase == .complete)
        store.applyActivity(canonicalFrame(11, "todo.updated", todoPayload([("Late phase", "in_progress")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        let activity = try #require(store.activities.first)
        #expect(activity.work?.currentPhase == "Rebuild the page")
        #expect(activity.work?.plan?.first?.content == "Rebuild the page")
    }

    @Test func todoUpdatedBeforeItsRecordIsPendingAndStaysInItsOwnExecution() throws {
        let store = ChatHarness().presence
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "first-turn"]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(5, "todo.updated", todoPayload([("First phase", "in_progress")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        // The next execution's plan arrives before its record exists:
        // it is retained as pending, and the first record is untouched.
        store.applyActivity(canonicalFrame(20, "todo.updated", todoPayload([("Second phase", "in_progress")]), generation: 2),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.count == 1)
        #expect(store.activities.first?.work?.currentPhase == "First phase")
        // When the second execution's record appears, the pending plan
        // lands on it alone.
        store.applyActivity(canonicalFrame(22, "message.start", ["turn_id": "second-turn"], generation: 2),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.count == 2)
        let second = try #require(store.activities.first { $0.work?.execution?.generation == 2 })
        #expect(second.work?.currentPhase == "Second phase")
        let first = try #require(store.activities.first { $0.work?.execution?.generation == 1 })
        #expect(first.work?.currentPhase == "First phase")
        // The plan and its phase survive a relaunch decode (parking /
        // restoration go through the persisted record).
        let data = try JSONEncoder().encode(store.activities)
        let restored = PresenceStore.settledAfterRelaunch(try JSONDecoder().decode([ProfileActivity].self, from: data))
        #expect(restored.first { $0.work?.execution?.generation == 2 }?.work?.plan?.count == 1)
        #expect(restored.first { $0.work?.execution?.generation == 2 }?.work?.currentPhase == "Second phase")
    }

    // MARK: - Checkpoint 4 planning safeguards

    @Test func multipleInProgressItemsSelectTheFirstInPlanOrder() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "plan", prompt: "Tidy",
                                            submission: nil, legacy: true)
        h.presence.updateWork(id) { work in
            work.reduce(.planUpdated([.init(content: "First phase", status: "in_progress"),
                                      .init(content: "Second phase", status: "in_progress"),
                                      .init(content: "Later", status: "pending")]), sequence: 1)
        }
        // Deterministic, no invented priority: the earliest
        // unfinished objective in the agent's own order wins.
        #expect(h.presence.activity(id)?.work?.currentPhase == "First phase")
        #expect(h.presence.activity(id)?.work?.livePhase == "First phase")
    }

    @Test func settledExecutionsHaveNoLivePhase() throws {
        for ending in [ActivityWork.Phase.paused, .complete, .failed, .interrupted] {
            let h = ChatHarness()
            let id = h.presence.newActivityWork(conversation: "plan", prompt: "Tidy",
                                                submission: nil, legacy: true)
            h.presence.updateWork(id) { work in
                work.reduce(.planUpdated([.init(content: "Phase", status: "in_progress")]), sequence: 1)
                work.reduce(.ending(ending, userRow: nil), sequence: 2)
            }
            let work = try #require(h.presence.activity(id)?.work)
            // The record keeps the phase it ended with; the live
            // line may never present it as active.
            #expect(work.currentPhase == "Phase")
            #expect(work.livePhase == nil)
        }
    }

    @Test func unfinishedPlanItemsSurviveTheEnding() throws {
        for ending in [ActivityWork.Phase.complete, .failed, .interrupted] {
            let h = ChatHarness()
            let id = h.presence.newActivityWork(conversation: "plan", prompt: "Tidy",
                                                submission: nil, legacy: true)
            h.presence.updateWork(id) { work in
                work.reduce(.planUpdated([.init(content: "Raise timeout", status: "completed"),
                                          .init(content: "Renew login (token missing)", status: "cancelled"),
                                          .init(content: "Write summary", status: "in_progress")]), sequence: 1)
            }
            #expect(h.presence.activity(id)?.work?.detailPlan.count == 3)
            h.presence.updateWork(id) { $0.reduce(.ending(ending, userRow: nil), sequence: 2) }
            let work = try #require(h.presence.activity(id)?.work)
            // The recorded steps tell what was done; what was not done stays.
            #expect(work.detailPlan.map(\.content) == ["Renew login (token missing)", "Write summary"])
        }
    }

    @Test func sequenceLessPlanCannotOverwriteASequencedPlan() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "plan", prompt: "Tidy",
                                            submission: nil, legacy: true)
        h.presence.updateWork(id) { work in
            work.reduce(.planUpdated([.init(content: "Sequenced", status: "in_progress")]), sequence: 10)
            work.reduce(.planUpdated([.init(content: "Unsequenced", status: "in_progress")]), sequence: nil)
        }
        #expect(h.presence.activity(id)?.work?.currentPhase == "Sequenced")
    }

    @Test func aNewAuthorityEpochRestartsPlanOrdering() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "plan", prompt: "Tidy",
                                            submission: nil, legacy: true)
        h.presence.updateWork(id) { work in
            work.execution = .init(authority: 1, generation: 1, admission: nil)
            work.reduce(.planUpdated([.init(content: "Old epoch", status: "in_progress")]), sequence: 10)
            // A new authority epoch restarts the wire sequence: its
            // low numbers are not stale against the old epoch's.
            work.execution = .init(authority: 2, generation: 1, admission: nil)
            work.reduce(.planUpdated([.init(content: "New epoch", status: "in_progress")]), sequence: 3)
        }
        #expect(h.presence.activity(id)?.work?.currentPhase == "New epoch")
    }

    @Test func pendingPlansAreBoundedAndExpire() throws {
        let store = ChatHarness().presence
        // Twenty-five unmatched updates for distinct executions:
        // the store never holds more than the bounded limit.
        for generation in 100..<125 {
            store.applyActivity(canonicalFrame(5, "todo.updated", todoPayload([("Phase \(generation)", "in_progress")]), generation: generation),
                                conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        }
        #expect(store.pendingActivityPlans.count <= PresenceStore.pendingPlanLimit)
        #expect(store.activities.isEmpty)
        // An expired pending plan does not land when its record
        // finally appears.
        let key = try #require(PresenceStore.pendingPlanKey(
            conversation: Fixture.conversation,
            execution: .init(authority: 741, generation: 7, admission: "gen2-admission"), turn: nil))
        store.pendingActivityPlans[key] = .init(plan: [.init(content: "Stale phase", status: "in_progress")],
                                                sequence: 5,
                                                execution: .init(authority: 741, generation: 7, admission: "gen2-admission"),
                                                turn: nil, receivedAt: Date().addingTimeInterval(-601))
        store.applyActivity(["type": "message.start", "seq": 9, "session_id": Fixture.runtime,
                             "authority_epoch": 741, "execution_generation": 7,
                             "admission_id": "gen2-admission",
                             "payload": ["turn_id": "late-turn"]],
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.pendingActivityPlans[key] == nil)
        #expect(store.activities.first?.work?.currentPhase == nil)
    }

    @Test func productionPathPlanStaysStableAcrossOperationsAndConversations() throws {
        let store = ChatHarness().presence
        let other = "other-conversation"
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "seq-turn"]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(3, "todo.updated", todoPayload([("Audit the code", "in_progress"),
                                                                           ("Ship it", "pending")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        // Several operations run under the one stable phase.
        for (seq, call) in [(4, "r1"), (6, "r2")] {
            store.applyActivity(canonicalFrame(seq, "tool.start",
                                               ["tool_id": call, "tool_call_id": call, "name": "read_file",
                                                "args": ["path": "/tmp/Now.md"]]),
                                conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
            store.applyActivity(canonicalFrame(seq + 1, "tool.complete",
                                               ["tool_id": call, "tool_call_id": call, "name": "read_file", "is_error": false,
                                                "result": "{\"exit_code\":0}"]),
                                conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
            #expect(store.activities.first?.work?.livePhase == "Audit the code")
        }
        // An unrelated conversation running concurrently keeps its
        // own record and never inherits this plan.
        store.applyActivity(canonicalFrame(4, "message.start", ["turn_id": "other-turn"]),
                            conversation: other, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first { $0.conversation == other }?.work?.currentPhase == nil)
        // The phase transitions when the host's plan does.
        store.applyActivity(canonicalFrame(9, "todo.updated", todoPayload([("Audit the code", "completed"),
                                                                           ("Ship it", "in_progress")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first { $0.conversation == Fixture.conversation }?.work?.livePhase == "Ship it")
        // Parking / restoration: the plan and phase survive a
        // relaunch decode of the persisted records.
        let data = try JSONEncoder().encode(store.activities)
        let restored = PresenceStore.settledAfterRelaunch(try JSONDecoder().decode([ProfileActivity].self, from: data))
        #expect(restored.first { $0.conversation == Fixture.conversation }?.work?.currentPhase == "Ship it")
        // Completion settles the record: no live phase remains, and
        // a stale late update is rejected.
        store.applyActivity(canonicalFrame(12, "message.complete", ["status": "complete", "text": "Done."]),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        let settled = try #require(store.activities.first { $0.conversation == Fixture.conversation })
        #expect(settled.work?.livePhase == nil)
        store.applyActivity(canonicalFrame(11, "todo.updated", todoPayload([("Zombie phase", "in_progress")])),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first { $0.conversation == Fixture.conversation }?.work?.currentPhase == "Ship it")
    }

    // MARK: - Authority validation (ChatGPT reply 7)

    @Test func delayedPlanFromAnObsoleteEpochCannotReclaimAfterATransition() throws {
        let store = ChatHarness().presence
        // Authority A (741) is established by the execution's start;
        // its plan is received.
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "a-turn"], authority: 741),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(5, "todo.updated", todoPayload([("A phase", "in_progress")]), authority: 741),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first { $0.work?.execution?.authority == 741 }?.work?.currentPhase == "A phase")
        // A legitimate session transition establishes authority B
        // (742): a new execution starts under it.
        store.applyActivity(canonicalFrame(6, "message.start", ["turn_id": "b-turn"], authority: 742),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        // B's LOWER sequence numbers are accepted — its ordering is
        // its own epoch's, not stale against A's.
        store.applyActivity(canonicalFrame(3, "todo.updated", todoPayload([("B phase", "in_progress")]), authority: 742),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first { $0.work?.execution?.authority == 742 }?.work?.currentPhase == "B phase")
        // A delayed event from A, even with a far higher sequence,
        // is rejected: it neither reclaims B's plan nor is retained
        // as pending, and A's own record keeps the plan it had.
        let pendingBefore = store.pendingActivityPlans.count
        store.applyActivity(canonicalFrame(99, "todo.updated", todoPayload([("Zombie A phase", "in_progress")]), authority: 741),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first { $0.work?.execution?.authority == 742 }?.work?.currentPhase == "B phase")
        #expect(store.activities.first { $0.work?.execution?.authority == 741 }?.work?.currentPhase == "A phase")
        #expect(store.pendingActivityPlans.count == pendingBefore)
        #expect(store.sessionPlanAuthority[Fixture.conversation] == 742)
    }

    @Test func pendingPlanFromAnObsoleteEpochCannotDrainIntoTheNewExecution() throws {
        let store = ChatHarness().presence
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "a-turn"], authority: 741),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        // A's next execution's plan arrives before its record: it is
        // retained as pending under A's epoch.
        store.applyActivity(canonicalFrame(20, "todo.updated", todoPayload([("Pending A phase", "in_progress")]),
                                           generation: 2, authority: 741),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.pendingActivityPlans.count == 1)
        // The session transitions to B instead: B's record for the
        // same generation appears, and A's pending plan does NOT
        // drain into it.
        store.applyActivity(canonicalFrame(21, "message.start", ["turn_id": "b-turn"], generation: 2, authority: 742),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        let b = try #require(store.activities.first { $0.work?.execution?.authority == 742 })
        #expect(b.work?.currentPhase == nil)
        // Defense in depth at drain time: a pending entry stored
        // under B's own key but carrying A's execution is dropped,
        // not applied, when B's record is next touched.
        let bKey = try #require(PresenceStore.pendingPlanKey(
            conversation: Fixture.conversation,
            execution: .init(authority: 742, generation: 2, admission: "gen2-admission"), turn: nil))
        store.pendingActivityPlans[bKey] = .init(plan: [.init(content: "Smuggled A phase", status: "in_progress")],
                                                 sequence: 30,
                                                 execution: .init(authority: 741, generation: 2, admission: "gen2-admission"),
                                                 turn: nil)
        store.applyActivity(canonicalFrame(22, "tool.start",
                                           ["tool_id": "b1", "tool_call_id": "b1", "name": "read_file",
                                            "args": ["path": "/tmp/Now.md"]], generation: 2, authority: 742),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.pendingActivityPlans[bKey] == nil)
        #expect(store.activities.first { $0.id == b.id }?.work?.currentPhase == nil)
    }

    @Test func snapshotReconnectionPreservesTheEstablishedAuthority() throws {
        let store = ChatHarness().presence
        store.applyActivity(canonicalFrame(2, "message.start", ["turn_id": "a-turn"], authority: 741),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        store.applyActivity(canonicalFrame(5, "todo.updated", todoPayload([("A phase", "in_progress")]), authority: 741),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        // Reconnection/restoration: the host snapshot re-states the
        // SAME authority — the established epoch is preserved, and a
        // foreign epoch's delayed update is still rejected after it.
        let restored = store.activityAtSnapshot(conversation: Fixture.conversation, authority: 741, generation: 1,
                                                running: true, epoch: nil, sequence: 6)
        #expect(restored != nil)
        #expect(store.sessionPlanAuthority[Fixture.conversation] == 741)
        store.applyActivity(canonicalFrame(99, "todo.updated", todoPayload([("Foreign phase", "in_progress")]), authority: 743),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first { $0.work?.execution?.authority == 741 }?.work?.currentPhase == "A phase")
        // A snapshot carrying a NEW authority is the legitimate
        // transition: it establishes B, whose lower sequences land.
        _ = store.activityAtSnapshot(conversation: Fixture.conversation, authority: 742, generation: 1,
                                     running: true, epoch: nil, sequence: 1)
        #expect(store.sessionPlanAuthority[Fixture.conversation] == 742)
        store.applyActivity(canonicalFrame(3, "todo.updated", todoPayload([("B phase", "in_progress")]), authority: 742),
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: true, preferred: nil)
        #expect(store.activities.first { $0.work?.execution?.authority == 742 }?.work?.currentPhase == "B phase")
    }

    @Test func aPlanEventCannotMoveARecordsEpochByItself() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "plan", prompt: "Tidy",
                                            submission: nil, legacy: true)
        h.presence.updateWork(id) { work in
            work.execution = .init(authority: 1, generation: 1, admission: nil)
            work.reduce(.planUpdated([.init(content: "Old epoch", status: "in_progress")]),
                        sequence: 10, planEventAuthority: 1)
            // The record's execution is re-bound by a non-plan path:
            // the new epoch's low sequence is not stale.
            work.execution = .init(authority: 2, generation: 1, admission: nil)
            work.reduce(.planUpdated([.init(content: "New epoch", status: "in_progress")]),
                        sequence: 3, planEventAuthority: 2)
            // A delayed update claiming the OLD epoch, with a far
            // higher sequence, cannot reclaim the plan.
            work.reduce(.planUpdated([.init(content: "Zombie", status: "in_progress")]),
                        sequence: 100, planEventAuthority: 1)
        }
        #expect(h.presence.activity(id)?.work?.currentPhase == "New epoch")
        #expect(h.presence.activity(id)?.work?.planAuthority == 2)
    }

    @Test func legacyPlanEventsKeepExistingBehaviorWithoutCanonicalAuthority() throws {
        let store = ChatHarness().presence
        // No canonical authority exists for a legacy session: frames
        // carry no session authority to validate against, and plan
        // updates keep landing by sequence exactly as before — an
        // authority_epoch field on a legacy frame changes nothing.
        store.applyActivity(["type": "message.start", "session_id": Fixture.runtime,
                             "payload": ["turn_id": "legacy-turn"]],
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: false, preferred: nil)
        store.applyActivity(["type": "todo.updated", "seq": 5, "session_id": Fixture.runtime,
                             "authority_epoch": 1,
                             "payload": ["turn_id": "legacy-turn",
                                         "todos": [["content": "First", "status": "in_progress"]]]],
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: false, preferred: nil)
        #expect(store.activities.first?.work?.currentPhase == "First")
        store.applyActivity(["type": "todo.updated", "seq": 6, "session_id": Fixture.runtime,
                             "authority_epoch": 2,
                             "payload": ["turn_id": "legacy-turn",
                                         "todos": [["content": "Second", "status": "in_progress"]]]],
                            conversation: Fixture.conversation, session: Fixture.runtime, canonical: false, preferred: nil)
        #expect(store.activities.first?.work?.currentPhase == "Second")
        #expect(store.sessionPlanAuthority[Fixture.conversation] == nil)
    }

    /// Chat-level (reply 6, point i): the record tests prove a plan
    /// phase exists; this proves what the pill actually DISPLAYS while
    /// an approval is pending mid-plan. The displayed line is asserted
    /// through HermesChat.currentStatusLine — the one selection the
    /// live label is published from — and through presence.liveStep,
    /// the published label itself.
    @Test func approvalDuringAnActivePlanOwnsTheDisplayedStatusLine() throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        let id = try #require(h.presence.activities.first?.id)
        h.presence.updateWork(id) { work in
            work.reduce(.planUpdated([.init(content: "Audit the code", status: "in_progress"),
                                      .init(content: "Ship it", status: "pending")]), sequence: 1)
        }
        // A specific operation owns the displayed line while running.
        h.chat.handleEvent(["type": "tool.start",
                            "payload": ["name": "terminal", "tool_id": "a", "args": ["command": "uptime"]]])
        #expect(h.chat.currentStatusLine() == "Checking uptime")
        #expect(h.presence.liveStep == "Checking uptime")
        h.chat.handleEvent(["type": "tool.complete",
                            "payload": ["name": "terminal", "tool_id": "a", "result": ["exit_code": 0]]])
        #expect(h.chat.currentStatusLine() == "Reviewing code")
        #expect(h.presence.liveStep == "Checking uptime") // Still inside the reading interval.

        // The host asks for approval mid-plan. RootView syncs the open
        // request into the presence store; the harness mirrors that
        // sync exactly (open, unresolved card -> openRequests).
        _ = h.ask()
        h.presence.openRequests = h.messages.compactMap { message in
            message.request.flatMap { $0.resolved == nil
                ? OpenRequest(messageID: message.id, request: $0, text: message.text) : nil }
        }
        #expect(h.chat.waitingOnYou == true)
        // The plan is still on the record — it is the DISPLAY that the
        // approval owns, never the phase.
        #expect(h.presence.activity(id)?.work?.livePhase == "Audit the code")
        #expect(h.chat.currentStatusLine() == "Waiting for your answer")
        h.chat.handleEvent(["type": "reasoning.delta", "payload": ["text": "still working"]])
        #expect(h.presence.liveStep == "Waiting for your answer")

        // Once the request is answered (the same sync, now empty),
        // the plan phase owns the displayed line again.
        h.presence.openRequests = []
        h.chat.handleEvent(["type": "reasoning.delta", "payload": ["text": "resumed"]])
        #expect(h.chat.currentStatusLine() == "Reviewing code")
        #expect(h.presence.liveStep == "Reviewing code")
    }

    // MARK: - Genuine host capture replay (Checkpoint 4, Task 2)

    /// The sanitized genuine capture (genuine-todo-updated-capture.json,
    /// Task 1): a disposable host session's real frames. The envelope is
    /// legacy — params carry only type / session_id / seq / payload, no
    /// authority, generation or admission fields exist on this path, and
    /// none are invented here. Session identity is the ownership
    /// evidence. Plan snapshots are FULL every time; the todo_list
    /// tool.complete carries the same snapshot as the todo.updated that
    /// follows it (payload.todos + payload.revision, duplicated from
    /// the result). Statuses are the host's own: revision 1 is
    /// ALL PENDING (the agent marks items only at transitions).
    private func genuineTodos(_ revision: Int) -> [[String: Any]] {
        let statuses: [Int: [String]] = [
            1: ["pending", "pending", "pending"],
            2: ["completed", "in_progress", "pending"],
            3: ["completed", "completed", "in_progress"],
            4: ["completed", "completed", "completed"],
        ]
        let contents = ["Create the probe files", "Verify the probe files", "Write the probe summary"]
        return (0..<3).map { ["id": "\( $0 + 1)", "content": contents[$0], "status": statuses[revision]![$0]] }
    }

    private func genuineFrame(_ seq: Int, _ type: String, _ payload: [String: Any],
                              session: String? = nil) -> [String: Any] {
        ["type": type, "seq": seq, "session_id": session ?? Fixture.runtime, "payload": payload]
    }

    private func genuineTodoResult(_ revision: Int) -> String {
        let items = genuineTodos(revision).map {
            "{\"id\":\"\($0["id"]!)\",\"content\":\"\($0["content"]!)\",\"status\":\"\($0["status"]!)\"}"
        }.joined(separator: ",")
        return "{\"todos\":[\(items)],\"revision\":\(revision)}"
    }

    /// Replays the genuine plan-bearing frames through PresenceStore
    /// (the production reducer the chat's dispatcher calls), in wire
    /// order, with the chat's own preferred-record chaining.
    private func replayGenuinePlan(on store: PresenceStore, throughRevision: Int) -> UUID? {
        var pref = store.applyActivity(genuineFrame(2, "message.start", ["turn_id": "genuine-turn"]),
                                       conversation: Fixture.conversation, session: Fixture.runtime,
                                       canonical: false, preferred: nil)
        func apply(_ seq: Int, _ type: String, _ payload: [String: Any]) {
            pref = store.applyActivity(genuineFrame(seq, type, payload),
                                       conversation: Fixture.conversation, session: Fixture.runtime,
                                       canonical: false, preferred: pref) ?? pref
        }
        func todoCycle(_ revision: Int, completeSeq: Int, call: String) {
            apply(completeSeq - 1, "tool.start", ["tool_id": call, "tool_call_id": call, "name": "todo_list", "args": [String: String]()])
            apply(completeSeq, "tool.complete", ["tool_id": call, "tool_call_id": call, "name": "todo_list",
                                                 "is_error": false, "result": genuineTodoResult(revision),
                                                 "todos": genuineTodos(revision), "revision": revision])
            apply(completeSeq + 1, "todo.updated", ["todos": genuineTodos(revision), "revision": revision])
        }
        func op(_ seq: Int, _ name: String, _ call: String) {
            apply(seq, "tool.start", ["tool_id": call, "tool_call_id": call, "name": name, "args": ["path": "/tmp/probe.txt"]])
            apply(seq + 1, "tool.complete", ["tool_id": call, "tool_call_id": call, "name": name,
                                             "is_error": false, "result": "{\"exit_code\":0}"])
        }
        todoCycle(1, completeSeq: 360, call: "todo1")
        if throughRevision == 1 { return pref }
        op(371, "write_file", "w1"); op(388, "write_file", "w2")
        todoCycle(2, completeSeq: 396, call: "todo2")
        if throughRevision == 2 { return pref }
        op(403, "read_file", "r1")
        todoCycle(3, completeSeq: 412, call: "todo3")
        if throughRevision == 3 { return pref }
        op(418, "write_file", "w3")
        todoCycle(4, completeSeq: 431, call: "todo4")
        return pref
    }

    @Test func genuineCaptureReplayShowsPhaseContinuityOnTheProductionPath() throws {
        let store = ChatHarness().presence
        // Through revision 1: the all-pending opening snapshot. The
        // first pending item is the displayed objective, and its
        // host status is NOT rewritten to in_progress.
        var pref = replayGenuinePlan(on: store, throughRevision: 1)
        var work = try #require(store.activities.first?.work)
        #expect(store.activities.count == 1)
        #expect(work.plan?.count == 3)
        #expect(work.plan?.map(\.status) == ["pending", "pending", "pending"])
        #expect(work.currentPhase == "Create the probe files")
        #expect(work.livePhase == "Create the probe files")
        // The duplicate snapshot (tool result at 360, todo.updated at
        // 361) created no duplicate state: one plan, one planning call.
        #expect(work.calls.filter { $0.planning == true }.count == 1)

        // An event from an unrelated session cannot touch the record.
        let rejected = store.applyActivity(genuineFrame(500, "todo.updated",
                                                        ["todos": genuineTodos(2), "revision": 2], session: "other-session"),
                                           conversation: Fixture.conversation, session: Fixture.runtime,
                                           canonical: false, preferred: pref)
        #expect(rejected == nil)
        #expect(store.activities.first?.work?.currentPhase == "Create the probe files")
        // Nor can the plan leak into an unrelated conversation.
        store.applyActivity(genuineFrame(361, "todo.updated", ["todos": genuineTodos(1), "revision": 1]),
                            conversation: "other-conversation", session: Fixture.runtime,
                            canonical: false, preferred: nil)
        #expect(store.activities.first { $0.conversation == "other-conversation" }?.work?.plan == nil)

        // Continue the genuine sequence in a fresh store so the wire
        // order stays exactly as captured, checking each transition.
        let store2 = ChatHarness().presence
        pref = replayGenuinePlan(on: store2, throughRevision: 2)
        work = try #require(store2.activities.first?.work)
        // Two write_file operations ran under item 1 (in the full
        // replay below they sit between revisions 1 and 2); at
        // revision 2 the phase has moved to the second objective and
        // the completed first item no longer shows as a phase.
        #expect(work.currentPhase == "Verify the probe files")
        #expect(work.livePhase == "Verify the probe files")
        // Parking / restoration mid-run: the persisted record keeps
        // the plan verbatim (statuses unmutated) and its phase.
        let data = try JSONEncoder().encode(store2.activities)
        let restored = PresenceStore.settledAfterRelaunch(try JSONDecoder().decode([ProfileActivity].self, from: data))
        #expect(restored.first?.work?.plan?.map(\.status) == ["completed", "in_progress", "pending"])
        #expect(restored.first?.work?.currentPhase == "Verify the probe files")

        let store3 = ChatHarness().presence
        pref = replayGenuinePlan(on: store3, throughRevision: 4)
        work = try #require(store3.activities.first?.work)
        // The two write operations are visible steps; the four
        // planning calls are records only, never steps.
        #expect(work.calls.filter { $0.planning == true }.count == 4)
        #expect(store3.activities.first?.steps.count == 4)
        // Revision 4 settles every item: the plan is retained, the
        // phase is gone.
        #expect(work.plan?.count == 3)
        #expect(work.currentPhase == nil)
        #expect(work.livePhase == nil)
        // A stale revision-2 snapshot replayed late (seq 397 < 432)
        // cannot regress the settled plan.
        store3.applyActivity(genuineFrame(397, "todo.updated", ["todos": genuineTodos(2), "revision": 2]),
                             conversation: Fixture.conversation, session: Fixture.runtime,
                             canonical: false, preferred: pref)
        #expect(store3.activities.first?.work?.plan?.map(\.status) == ["completed", "completed", "completed"])
        // Completion ends the execution; a post-terminal plan update
        // is ignored and no live phase remains.
        store3.applyActivity(genuineFrame(488, "message.complete", ["status": "complete"]),
                             conversation: Fixture.conversation, session: Fixture.runtime,
                             canonical: false, preferred: pref)
        #expect(store3.activities.first?.work?.phase == .complete)
        store3.applyActivity(genuineFrame(500, "todo.updated", ["todos": genuineTodos(2), "revision": 2]),
                             conversation: Fixture.conversation, session: Fixture.runtime,
                             canonical: false, preferred: pref)
        #expect(store3.activities.first?.work?.livePhase == nil)
        #expect(store3.activities.first?.work?.plan?.map(\.status) == ["completed", "completed", "completed"])
    }

    @Test func genuineCaptureInterruptionClearsTheLivePhase() throws {
        let store = ChatHarness().presence
        let pref = replayGenuinePlan(on: store, throughRevision: 2)
        #expect(store.activities.first?.work?.livePhase == "Verify the probe files")
        store.applyActivity(genuineFrame(450, "message.complete", ["status": "interrupted"]),
                            conversation: Fixture.conversation, session: Fixture.runtime,
                            canonical: false, preferred: pref)
        let work = try #require(store.activities.first?.work)
        #expect(work.phase == .interrupted)
        #expect(work.livePhase == nil)
        // The record keeps the phase it was interrupted in, for
        // inspection; nothing live presents it as active.
        #expect(work.currentPhase == "Verify the probe files")
    }

    /// The same genuine sequence through HermesChat itself: the pill
    /// (presence.liveStep / currentStatusLine) shows a compact objective between operations, transitions at
    /// revisions 2 and 3, yield to an approval, and clear at the end.
    @Test func genuineCaptureShowsOperationOverCompactObjective() async throws {
        let h = ChatHarness()
        h.chat.runtimeID = Fixture.runtime
        h.chat.storedKey = Fixture.runtime
        h.chat.shownID = Fixture.conversation
        h.chat.attachForSubmissionTest()
        #expect(await h.chat.submit(text: "Run the probe plan", attachments: []))
        func event(_ seq: Int, _ type: String, _ payload: [String: Any]) {
            h.chat.handleEvent(genuineFrame(seq, type, payload))
        }
        func pillIs(_ expected: String?) async -> Bool {
            for _ in 0..<100 {
                if h.presence.liveStep == expected && h.chat.currentStatusLine() == expected { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return h.presence.liveStep == expected && h.chat.currentStatusLine() == expected
        }
        event(2, "message.start", ["turn_id": "genuine-turn"])
        // Revision 1 (all pending) via the genuine pair: tool result
        // then todo.updated with the identical snapshot.
        event(359, "tool.start", ["tool_id": "todo1", "tool_call_id": "todo1", "name": "todo_list", "args": [String: String]()])
        event(360, "tool.complete", ["tool_id": "todo1", "tool_call_id": "todo1", "name": "todo_list",
                                     "is_error": false, "result": genuineTodoResult(1),
                                     "todos": genuineTodos(1), "revision": 1])
        event(361, "todo.updated", ["todos": genuineTodos(1), "revision": 1])
        #expect(await pillIs("Preparing files"))
        // Each known operation takes precedence over the objective while running.
        for (seq, call) in [(371, "w1"), (388, "w2")] {
            event(seq, "tool.start", ["tool_id": call, "tool_call_id": call, "name": "write_file", "args": ["path": "/tmp/probe.txt"]])
            #expect(h.chat.currentStatusLine() == "Editing probe.txt")
            event(seq + 1, "tool.complete", ["tool_id": call, "tool_call_id": call, "name": "write_file",
                                             "is_error": false, "result": "{\"exit_code\":0}"])
            #expect(await pillIs("Preparing files"))
        }
        // Revision 2 transitions the pill to the second objective.
        event(395, "tool.start", ["tool_id": "todo2", "tool_call_id": "todo2", "name": "todo_list", "args": [String: String]()])
        event(396, "tool.complete", ["tool_id": "todo2", "tool_call_id": "todo2", "name": "todo_list",
                                     "is_error": false, "result": genuineTodoResult(2),
                                     "todos": genuineTodos(2), "revision": 2])
        event(397, "todo.updated", ["todos": genuineTodos(2), "revision": 2])
        #expect(await pillIs("Verifying results"))
        // An approval mid-plan owns the displayed line; the phase
        // returns when the request is answered.
        _ = h.ask()
        h.presence.openRequests = h.messages.compactMap { message in
            message.request.flatMap { $0.resolved == nil
                ? OpenRequest(messageID: message.id, request: $0, text: message.text) : nil }
        }
        #expect(h.chat.currentStatusLine() == "Waiting for your answer")
        h.presence.openRequests = []
        event(403, "tool.start", ["tool_id": "r1", "tool_call_id": "r1", "name": "read_file", "args": ["path": "/tmp/probe.txt"]])
        #expect(await pillIs("Reading probe.txt"))
        event(404, "tool.complete", ["tool_id": "r1", "tool_call_id": "r1", "name": "read_file",
                                     "is_error": false, "result": "{\"exit_code\":0}"])
        // Revision 3 transitions to the third objective; revision 4
        // and the turn's completion clear the live phase.
        event(411, "tool.start", ["tool_id": "todo3", "tool_call_id": "todo3", "name": "todo_list", "args": [String: String]()])
        event(412, "tool.complete", ["tool_id": "todo3", "tool_call_id": "todo3", "name": "todo_list",
                                     "is_error": false, "result": genuineTodoResult(3),
                                     "todos": genuineTodos(3), "revision": 3])
        event(413, "todo.updated", ["todos": genuineTodos(3), "revision": 3])
        #expect(await pillIs("Preparing summary"))
        event(430, "tool.start", ["tool_id": "todo4", "tool_call_id": "todo4", "name": "todo_list", "args": [String: String]()])
        event(431, "tool.complete", ["tool_id": "todo4", "tool_call_id": "todo4", "name": "todo_list",
                                     "is_error": false, "result": genuineTodoResult(4),
                                     "todos": genuineTodos(4), "revision": 4])
        event(432, "todo.updated", ["todos": genuineTodos(4), "revision": 4])
        #expect(h.presence.activities.first?.work?.currentPhase == nil)
        // A delayed older plan must not reappear via the status fallback.
        event(405, "todo.updated", ["todos": genuineTodos(2), "revision": 2])
        #expect(h.presence.activities.first?.work?.livePhase == nil)
        #expect(h.chat.currentStatusLine() != "Verifying results")
        event(488, "message.complete", ["status": "complete", "text": "Done."])
        #expect(h.presence.activities.first?.work?.livePhase == nil)
    }

    // MARK: Activity eligibility — the history is of work, not of talk

    @Test func ordinaryConversationTurnsStayOutOfTheActivityHistory() throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "greet"]])
        let id = try #require(h.presence.activities.first?.id)
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "Hi!"]])
        // The execution stays tracked for lifecycle and replay, but it
        // did no work, so it never reaches the visible history.
        let entry = try #require(h.presence.activity(id))
        #expect(entry.work?.phase == .complete)
        #expect(!entry.isActivityEligible)
        #expect(!h.presence.visibleActivities.contains { $0.id == id })
    }

    @Test func aSingleMeaningfulOperationQualifiesAsActivity() throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "t1"]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "search_files", "tool_id": "s1",
                                                              "args": ["pattern": "Unit tests"]]])
        let id = try #require(h.presence.activities.first?.id)
        #expect(h.presence.activity(id)?.work?.eligible == true)
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "search_files", "tool_id": "s1",
                                                                  "is_error": false, "result": ["total_count": 3]]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "Found them."]])
        #expect(h.presence.visibleActivities.contains { $0.id == id })
    }

    @Test func aFailedOperationStillQualifiesAsActivity() throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "f1"]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "terminal", "tool_id": "x",
                                                              "args": ["command": "make test"]]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "terminal", "tool_id": "x",
                                                                 "is_error": true, "result": "{\"exit_code\":1}"]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "error", "text": "It failed."]])
        let id = try #require(h.presence.activities.first?.id)
        #expect(h.presence.activity(id)?.work?.eligible == true)
        #expect(h.presence.visibleActivities.contains { $0.id == id })
    }

    @Test func internalHousekeepingAloneDoesNotCreateActivity() throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "h1"]])
        let planCall: [String: Any] = ["calls": [["name": "todo_list", "arguments": "{}"]]]
        for (id, name, args) in [
            ("d1", "tool_search", ["queries": ["mail"]] as [String: Any]),
            ("d2", "skill_view", ["name": "shop"]),
            ("d3", "tool_call", planCall),
        ] {
            h.chat.handleEvent(["type": "tool.start", "payload": ["name": name, "tool_id": id, "args": args]])
        }
        let record = try #require(h.presence.activities.first)
        #expect(record.work?.calls.isEmpty == false)
        #expect(record.isActivityEligible == false)
        // An explicit task plan is work evidence of its own.
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "todo_list", "tool_id": "p1", "args": [String: String]()]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "todo_list", "tool_id": "p1", "is_error": false,
                                                                 "result": ["todos": [["content": "Check the build", "status": "pending"]]]]])
        #expect(h.presence.activity(record.id)?.work?.plan?.map(\.content) == ["Check the build"])
        #expect(h.presence.activity(record.id)?.isActivityEligible == true)
        #expect(h.presence.activities.count == 1)
    }

    @Test func aConversationalTurnIsPromotedWhenWorkBegins() throws {
        let h = ChatHarness()
        h.chat.shownID = "promote"
        h.presence.shownConversation = "promote"
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": "p1"]])
        let id = try #require(h.presence.activities.first?.id)
        #expect(h.presence.visibleActivities.contains { $0.id == id } == false)
        // The turn begins doing actual work: the same record is
        // promoted, and no second record appears.
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "read_file", "tool_id": "r1",
                                                              "args": ["path": "/tmp/notes.md"]]])
        #expect(h.presence.visibleActivities.contains { $0.id == id })
        #expect(h.presence.activities.count == 1)
        #expect(h.presence.activities.first?.id == id)
    }

    @Test func eligibilitySurvivesPauseRelaunchAndColdRestore() throws {
        let h = ChatHarness()
        let id = h.presence.newActivityWork(conversation: "work", prompt: "Search the project",
                                             submission: nil, legacy: true)
        let op = ActivityWork.operation(name: "search_files", args: ["pattern": "Unit tests"])
        h.presence.updateWork(id) { work in
            work.reduce(.callStarted("s1", op.label, operation: op), sequence: 1)
            work.reduce(.callFinished("s1", op.label, .decode(["name": "search_files", "is_error": false,
                                                                "result": ["total_count": 2]]),
                                       wire: true, operation: op), sequence: 2)
            work.reduce(.ending(.paused, userRow: nil), sequence: 3)
        }
        let paused = try #require(h.presence.activity(id))
        #expect(paused.isActivityEligible)
        let reloaded = try JSONDecoder().decode(ProfileActivity.self, from: JSONEncoder().encode(paused))
        #expect(reloaded.isActivityEligible)
        // The same round trip keeps an empty conversational record out.
        let idleID = h.presence.newActivityWork(conversation: "work", prompt: "Hello there",
                                                submission: nil, legacy: true)
        h.presence.updateWork(idleID) { $0.reduce(.ending(.complete, userRow: nil), sequence: 1) }
        let idle = try #require(h.presence.activity(idleID))
        #expect(!idle.isActivityEligible)
        let idleReloaded = try JSONDecoder().decode(ProfileActivity.self, from: JSONEncoder().encode(idle))
        #expect(!idleReloaded.isActivityEligible)
        // And a cold relaunch of the store applies the same policy.
        let cold = ChatHarness()
        cold.presence.shownConversation = "work"
        cold.presence.activities = PresenceStore.settledAfterRelaunch([reloaded, idleReloaded])
        #expect(cold.presence.visibleActivities.map(\.id) == [reloaded.id])
    }

    @Test func externallyInitiatedExecutionsFollowTheSameEligibilityRule() throws {
        let h = ChatHarness()
        h.presence.applyActivity(["type": "message.start", "seq": 2, "session_id": "s", "payload": ["turn_id": "x1"],
                                  "authority_epoch": 901, "execution_generation": 4, "admission_id": "ext-1"],
                                 conversation: "external", session: "s", canonical: true, preferred: nil)
        let id = try #require(h.presence.activities.first?.id)
        #expect(h.presence.activity(id)?.isActivityEligible == false)
        h.presence.applyActivity(["type": "tool.start", "seq": 3, "session_id": "s",
                                  "payload": ["tool_call_id": "k1", "tool_id": "k1", "name": "search_files",
                                              "args": ["pattern": "Dependencies"]],
                                  "authority_epoch": 901, "execution_generation": 4, "admission_id": "ext-1"],
                                 conversation: "external", session: "s", canonical: true, preferred: nil)
        #expect(h.presence.activity(id)?.isActivityEligible == true)
        #expect(h.presence.activities.count == 1)
    }

    @Test func legacyHistoryKeepsRealEventsAndFiltersEmptyTalk() {
        let h = ChatHarness()
        let request = h.presence.log(.approval, title: "Allowed a command", summary: "Ran the build",
                                      envelope: "e1", command: "make")
        let narrated = h.presence.log(.chat, title: "Checked the diary", summary: "Read the week's notes",
                                      paragraph: "Hermes read the week's diary notes.")
        let talk = h.presence.log(.chat, title: "Said hello", summary: "Finished")
        let visible = Set(h.presence.visibleActivities.map(\.id))
        #expect(visible.contains(request))
        #expect(visible.contains(narrated))
        #expect(!visible.contains(talk))
    }

    // MARK: Parent ownership — internal continuations merge, never duplicate

    private func frame(_ type: String, _ seq: Int, _ payload: [String: Any],
                       authority: Int, generation: Int, admission: String,
                       session: String = "s") -> [String: Any] {
        ["type": type, "seq": seq, "session_id": session, "payload": payload,
         "authority_epoch": authority, "execution_generation": generation, "admission_id": admission]
    }

    /// A parent task as the device creates it: a submitted turn the
    /// gateway later confirms, owning its own execution identity.
    private func parent(_ h: ChatHarness, prompt: String, authority: Int, admission: String,
                        conversation: String = "work") -> UUID {
        let id = h.presence.newActivityWork(conversation: conversation, prompt: prompt, submission: nil, legacy: false)
        h.presence.updateWork(id) { work in
            work.execution = .init(authority: authority, generation: 1, admission: admission)
            work.reduce(.start)
        }
        return id
    }

    @Test func aDelegatedChildCompletesAfterItsParentIntoTheSameEntry() throws {
        let h = ChatHarness()
        func apply(_ event: [String: Any]) {
            h.presence.applyActivity(event, conversation: "work", session: "s", canonical: true, preferred: nil)
        }
        let parentID = parent(h, prompt: "Check Hermes delegation flows", authority: 901, admission: "a1")
        apply(frame("tool.start", 3, ["tool_call_id": "d1", "tool_id": "d1", "name": "delegate_task",
                                      "args": ["tasks": [["goal": "Research pricing"]]]],
                    authority: 901, generation: 1, admission: "a1"))
        apply(frame("subagent.spawn_requested", 4, ["subagent_id": "sa-1"],
                    authority: 901, generation: 1, admission: "a1"))
        apply(frame("message.complete", 5, ["status": "complete"], authority: 901, generation: 1, admission: "a1"))
        // The child finishes after the parent turn; the host has
        // removed the execution stamp, and the single-parent rule
        // joins it.
        apply(["type": "subagent.complete", "seq": 6, "session_id": "s",
               "payload": ["subagent_id": "sa-1", "status": "completed"]])
        let parentEntry = try #require(h.presence.activity(parentID))
        #expect(parentEntry.work?.children["sa-1"] == .completed)
        #expect(parentEntry.work?.phase == .complete)
        // The wake the completion opens is the parent's own
        // continuation, not a second task.
        apply(frame("message.start", 7, ["turn_id": "w1", "display_kind": "internal_notification"],
                    authority: 902, generation: 1, admission: "a2"))
        #expect(h.presence.activities.count == 1)
        #expect(h.presence.activity(parentID)?.work?.phase == .running)
        apply(frame("tool.start", 8, ["tool_call_id": "r1", "tool_id": "r1", "name": "read_file",
                                      "args": ["path": "/tmp/report.md"]],
                    authority: 902, generation: 1, admission: "a2"))
        apply(frame("message.complete", 9, ["status": "complete"], authority: 902, generation: 1, admission: "a2"))
        #expect(h.presence.activities.count == 1)
        let merged = try #require(h.presence.activity(parentID))
        #expect(Set(merged.work?.calls.map(\.id) ?? []) == ["d1", "r1"])
        #expect(merged.work?.phase == .complete)
        #expect(merged.title == "Check Hermes delegation flows")
        // One wake per completion: a second machinery turn no longer
        // has an unconsumed child to bind and opens its own record.
        apply(frame("message.start", 10, ["turn_id": "w2", "display_kind": "auto_continue"],
                    authority: 903, generation: 1, admission: "a3"))
        #expect(h.presence.activities.count == 2)
        #expect(h.presence.activity(parentID)?.work?.consumedCompletions == ["sa-1"])
    }

    @Test func aBackgroundProcessExitAfterItsParentFinishesUpdatesTheSameEntry() throws {
        let h = ChatHarness()
        func apply(_ event: [String: Any]) {
            h.presence.applyActivity(event, conversation: "work", session: "s", canonical: true, preferred: nil)
        }
        let parentID = parent(h, prompt: "Run the Activity regression suite", authority: 901, admission: "a1")
        apply(frame("tool.start", 3, ["tool_call_id": "t1", "tool_id": "t1", "name": "terminal",
                                      "args": ["command": "make test", "background": true]],
                    authority: 901, generation: 1, admission: "a1"))
        apply(frame("tool.complete", 4, ["tool_call_id": "t1", "tool_id": "t1", "name": "terminal",
                                         "is_error": false, "result": ["session_id": "proc-1", "status": "started"]],
                    authority: 901, generation: 1, admission: "a1"))
        apply(frame("message.complete", 5, ["status": "complete"], authority: 901, generation: 1, admission: "a1"))
        #expect(h.presence.activity(parentID)?.work?.processes["proc-1"] == .launched)
        // The process exits after the parent turn: the roster says so.
        h.presence.reconcileActivityProcesses([["session_id": "proc-1", "status": "exited", "exit_code": 0]],
                                               conversation: "work")
        #expect(h.presence.activity(parentID)?.work?.processes["proc-1"] == .exited)
        // The exit's report turn joins the parent, with the host's card.
        apply(frame("message.start", 6, ["turn_id": "w1", "display_kind": "process_complete",
                                         "display_text": "Background Process Finished: make test",
                                         "text": "[IMPORTANT: Background process proc-1 completed normally (exit code 0).\nCommand: make test\nOutput:\nall green\n]\n"],
                    authority: 902, generation: 1, admission: "a2"))
        #expect(h.presence.activities.count == 1)
        let merged = try #require(h.presence.activity(parentID))
        #expect(merged.work?.phase == .running)
        #expect(merged.work?.completionKind == "process_complete")
        #expect(merged.work?.completionReport == "all green")
        apply(frame("message.complete", 7, ["status": "complete"], authority: 902, generation: 1, admission: "a2"))
        #expect(h.presence.activity(parentID)?.work?.phase == .complete)
        #expect(h.presence.visibleActivities.map(\.id) == [parentID])
    }

    @Test func anUnrelatedBackgroundJobKeepsItsOwnEntry() throws {
        let h = ChatHarness()
        h.presence.applyActivity(frame("message.start", 2, ["turn_id": "w1",
                                                             "display_kind": "process_complete",
                                                             "display_text": "Background Process Finished: nightly build",
                                                             "text": "[IMPORTANT: Background process proc-7 completed normally (exit code 0).\nCommand: nightly build\nOutput:\nbuild 123 ok\n]\n"],
                                       authority: 901, generation: 1, admission: "a1"),
                                 conversation: "work", session: "s", canonical: true, preferred: nil)
        h.presence.applyActivity(frame("message.complete", 3, ["status": "complete"],
                                        authority: 901, generation: 1, admission: "a1"),
                                 conversation: "work", session: "s", canonical: true, preferred: nil)
        let entry = try #require(h.presence.activities.first)
        #expect(entry.title == "Background Process Finished")
        #expect(entry.work?.completionReport == "build 123 ok")
        #expect(entry.isActivityEligible)
        #expect(h.presence.visibleActivities.map(\.id) == [entry.id])
    }

    @Test func ambiguousOwnershipIsNeverInvented() throws {
        let h = ChatHarness()
        let leftID = parent(h, prompt: "Left task", authority: 910, admission: "a0", conversation: "task-left")
        let rightID = parent(h, prompt: "Right task", authority: 911, admission: "a1", conversation: "task-right")
        for (id, name, authority, admission) in [(leftID, "left", 910, "a0"), (rightID, "right", 911, "a1")] {
            let conversation = "task-\(name)"
            h.presence.applyActivity(frame("subagent.spawn_requested", 3, ["subagent_id": "sa-\(name)"],
                                            authority: authority, generation: 1, admission: admission),
                                     conversation: conversation, session: "s", canonical: true, preferred: nil)
            h.presence.applyActivity(frame("message.complete", 4, ["status": "complete"],
                                            authority: authority, generation: 1, admission: admission),
                                     conversation: conversation, session: "s", canonical: true, preferred: nil)
            h.presence.applyActivity(["type": "subagent.complete", "seq": 5, "session_id": "s",
                                      "payload": ["subagent_id": "sa-\(name)", "status": "completed"]],
                                     conversation: conversation, session: "s", canonical: true, preferred: nil)
        }
        // Each conversation owns one unconsumed completed child; a
        // wake in one of them binds to that conversation's parent
        // alone — the other is not its work.
        h.presence.applyActivity(frame("message.start", 30, ["turn_id": "w1", "display_kind": "internal_notification"],
                                        authority: 950, generation: 1, admission: "wake"),
                                 conversation: "task-left", session: "s", canonical: true, preferred: nil)
        #expect(h.presence.activity(leftID)?.work?.phase == .running)
        #expect(h.presence.activity(rightID)?.work?.phase == .complete)
        #expect(h.presence.activity(rightID)?.work?.continuations == nil)
    }

    @Test func aModelSwitchNeverJoinsATask() throws {
        let h = ChatHarness()
        func apply(_ event: [String: Any]) {
            h.presence.applyActivity(event, conversation: "work", session: "s", canonical: true, preferred: nil)
        }
        let parentID = parent(h, prompt: "Check Hermes delegation flows", authority: 901, admission: "a1")
        apply(frame("subagent.spawn_requested", 3, ["subagent_id": "sa-1"], authority: 901, generation: 1, admission: "a1"))
        apply(frame("message.complete", 4, ["status": "complete"], authority: 901, generation: 1, admission: "a1"))
        apply(["type": "subagent.complete", "seq": 5, "session_id": "s",
               "payload": ["subagent_id": "sa-1", "status": "completed"]])
        apply(frame("message.start", 6, ["turn_id": "w1", "display_kind": "model_switch"],
                    authority: 902, generation: 1, admission: "a2"))
        #expect(h.presence.activities.count == 2)
        #expect(h.presence.activity(parentID)?.work?.phase == .complete)
        #expect(h.presence.activity(parentID)?.work?.consumedCompletions == nil)
        let wake = try #require(h.presence.activities.first { $0.id != parentID })
        #expect(!wake.isActivityEligible)
    }

    @Test func continuationOwnershipSurvivesParkingAndColdRestore() throws {
        let h = ChatHarness()
        func apply(_ event: [String: Any]) {
            h.presence.applyActivity(event, conversation: "work", session: "s", canonical: true, preferred: nil)
        }
        let parentID = parent(h, prompt: "Check Hermes delegation flows", authority: 901, admission: "a1")
        apply(frame("subagent.spawn_requested", 3, ["subagent_id": "sa-1"], authority: 901, generation: 1, admission: "a1"))
        apply(frame("message.complete", 4, ["status": "complete"], authority: 901, generation: 1, admission: "a1"))
        apply(["type": "subagent.complete", "seq": 5, "session_id": "s",
               "payload": ["subagent_id": "sa-1", "status": "completed"]])
        apply(frame("message.start", 6, ["turn_id": "w1", "display_kind": "internal_notification"],
                    authority: 902, generation: 1, admission: "a2"))
        // Parked mid-wake, then the app restarts.
        h.presence.updateWork(parentID) { $0.reduce(.ending(.paused, userRow: nil), sequence: 7) }
        let reloaded = try JSONDecoder().decode(ProfileActivity.self,
                                                from: JSONEncoder().encode(try #require(h.presence.activity(parentID))))
        let cold = ChatHarness()
        cold.presence.activities = PresenceStore.settledAfterRelaunch([reloaded])
        // A late frame of the bound wake still finds its parent.
        cold.presence.applyActivity(frame("tool.start", 8, ["tool_call_id": "r2", "tool_id": "r2",
                                                            "name": "search_files", "args": ["pattern": "report"]],
                                          authority: 902, generation: 1, admission: "a2"),
                                    conversation: "work", session: "s", canonical: true, preferred: nil)
        #expect(cold.presence.activities.count == 1)
        let merged = try #require(cold.presence.activities.first)
        #expect(merged.work?.calls.contains { $0.id == "r2" } == true)
        #expect(merged.work?.consumedCompletions == ["sa-1"])
    }

    @MainActor
    @Test func aDelegationCompletionLandsInActivityAndLeavesTheTranscript() throws {
        let model = HarnessModel()
        model.seedDelegationLive()
        let bubbles = model.messages.filter { $0.completion != nil }
        #expect(bubbles.isEmpty, "the host's completion notice must not be a chat bubble")
        let entries = model.presence.activities
        #expect(entries.count == 1)
        let work = try #require(entries[0].work)
        #expect(work.children.values.contains(.completed))
        #expect(work.completionKind == "async_delegation_complete")
        #expect(work.completionReport?.contains("both finished") == true)
        // The wake is open, so the entry is live work of the task it
        // belongs to — not a finished second task, and not hidden.
        #expect(work.phase == .running)
        #expect(entries[0].isActivityEligible)
        // The wake's own closing frame cannot reopen or duplicate it.
        #expect(model.presence.activities.count == 1)
        #expect(model.messages.filter { $0.completion != nil }.isEmpty)
    }
}
