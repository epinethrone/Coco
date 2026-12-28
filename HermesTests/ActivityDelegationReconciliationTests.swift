import XCTest
import SwiftUI
@testable import Hermes

/// Delegated and background terminal-state reconciliation, and narration
/// publication scope. Additive: no protected test is changed.
@MainActor
final class ActivityDelegationReconciliationTests: XCTestCase {
    private func store(children: [String: ActivityWork.ChildState] = [:],
                       processes: [String: ActivityWork.ProcessState] = [:],
                       phase: ActivityWork.Phase = .complete) -> (PresenceStore, UUID) {
        let presence = PresenceStore(persistHistory: false)
        var entry = ProfileActivity(kind: .task, title: "Run checks", summary: "", paragraph: "", steps: [], conversation: "c1")
        var work = ActivityWork()
        work.phase = phase
        work.children = children
        work.processes = processes
        entry.work = work
        presence.activities = [entry]
        return (presence, entry.id)
    }

    func testConnectionLossMakesClosedRecordsDependentsUnconfirmedNotDone() {
        let (presence, id) = store(children: ["a": .running, "b": .completed], processes: ["p": .running])
        presence.disconnectActivityDependents(in: "c1")
        let work = presence.activities.first { $0.id == id }!.work!
        XCTAssertEqual(work.children["a"], .unknown)
        XCTAssertEqual(work.children["b"], .completed, "a confirmed outcome is never rewritten")
        XCTAssertEqual(work.processes["p"], .unknown)
        XCTAssertEqual(work.phase, .complete, "a closed record keeps its recorded end")
        XCTAssertFalse(presence.hasLiveActivityDependents(in: "c1"))
    }

    func testClosedTurnWithUnconfirmedDependentsDoesNotLookClean() {
        let (presence, id) = store(children: ["a": .running, "b": .completed], processes: ["p": .running])
        presence.disconnectActivityDependents(in: "c1")
        guard let entry = presence.activity(id) else { XCTFail("Missing entry"); return }
        XCTAssertEqual(entry.work?.phase, .complete)
        XCTAssertEqual(entry.rowStatusMark, .unconfirmed)
        XCTAssertEqual(entry.dependentAttention, "1 delegated task unconfirmed · 1 background task unconfirmed")
        XCTAssertEqual(ActivityDetail.badgeLabel(entry), "Complete")
        XCTAssertEqual(ActivityDetail.badgeTint(entry), ProfileActivity.amber)
        XCTAssertTrue(ProfileView.rowAccessibilityLabel(for: entry).contains("1 background task unconfirmed"))
    }

    func testDependentFailureAndTimeoutRemainDistinctAndSuccessClearsAttention() {
        let (presence, id) = store(children: ["a": .timedOut], processes: ["p": .failed])
        guard var entry = presence.activity(id) else { XCTFail("Missing entry"); return }
        XCTAssertEqual(entry.rowStatusMark, .failed)
        XCTAssertEqual(entry.dependentAttention, "1 background task failed · 1 delegated task timed out")
        XCTAssertEqual(ActivityDetail.badgeTint(entry), ProfileActivity.amber)
        entry.work?.children = ["a": .completed]
        entry.work?.processes = ["p": .exited]
        XCTAssertNil(entry.dependentAttention)
        XCTAssertNil(entry.rowStatusMark)
        XCTAssertEqual(ActivityDetail.badgeTint(entry), .green)
    }

    func testRosterThatOmitsALiveChildMakesItUnconfirmed() {
        let (presence, id) = store(children: ["a": .running, "b": .running])
        presence.reconcileActivityChildren([["subagent_id": "b", "status": "running"]], conversation: "c1")
        let work = presence.activities.first { $0.id == id }!.work!
        XCTAssertEqual(work.children["a"], .unknown)
        XCTAssertEqual(work.children["b"], .running)
    }

    func testUnconfirmedChildRecoversFromLaterHostWordButNeverFromSilence() {
        let (presence, id) = store(children: ["a": .unknown])
        presence.reconcileActivityChildren([], conversation: "c1")
        XCTAssertEqual(presence.activities.first { $0.id == id }!.work!.children["a"], .unknown)
        presence.reconcileActivityChildren([["subagent_id": "a", "status": "completed"]], conversation: "c1")
        XCTAssertEqual(presence.activities.first { $0.id == id }!.work!.children["a"], .completed)
    }

    func testTimeoutStaysDistinctFromFailureAndIsFinal() {
        let (presence, id) = store(children: ["a": .running])
        presence.reconcileActivityChildren([["subagent_id": "a", "status": "timeout"]], conversation: "c1")
        XCTAssertEqual(presence.activities.first { $0.id == id }!.work!.children["a"], .timedOut)
        presence.reconcileActivityChildren([["subagent_id": "a", "status": "running"]], conversation: "c1")
        XCTAssertEqual(presence.activities.first { $0.id == id }!.work!.children["a"], .timedOut)
    }

    func testNarrationQueueFencesAnAnswerThatArrivesAfterScopeChange() async {
        let queue = NarrationQueue(capacity: 1)
        let scope = queue.scope
        XCTAssertTrue(queue.canCommit(scope: scope))
        queue.invalidateScope()
        XCTAssertFalse(queue.canCommit(scope: scope), "an old owner's answer must not land")
        queue.shutdown()
        XCTAssertFalse(queue.enqueue(key: "k", priority: { .finalFocus }) {}, "a shut-down queue takes no work")
    }

    func testFailedOperationGivesTheRowAFailedMark() {
        let presence = PresenceStore(persistHistory: false)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "c-mark", prompt: "Email Sam the meeting notes",
                                          submission: nil, legacy: true)
        let send = ActivityWork.operation(name: "mcp__gmail__send_email", args: ["to": "sam@example.com"])
        presence.updateWork(id) { work in
            work.reduce(.start)
            work.reduce(.callStarted("m2", send.label, operation: send))
            work.reduce(.callFinished("m2", send.label, .init(verdict: .failed), wire: true, operation: send))
            work.reduce(.ending(.complete, userRow: nil))
        }
        XCTAssertEqual(presence.activity(id)?.rowStatusMark, .failed)
    }

    func testIdleDoesNotReopenFromAnOlderToolStartOrAfterConfirmedEnd() {
        var work = ActivityWork()
        work.reduce(.start, sequence: 10, epoch: "fixture-epoch")
        work.reduce(.idle, sequence: 20, epoch: "fixture-epoch")
        XCTAssertEqual(work.phase, .unknown)
        work.reduce(.callStarted("older", "Read", operation: nil), sequence: 19, epoch: "fixture-epoch")
        XCTAssertEqual(work.phase, .unknown)
        work.reduce(.callStarted("newer", "Read", operation: nil), sequence: 21, epoch: "fixture-epoch")
        XCTAssertEqual(work.phase, .running)
        work.reduce(.ending(.complete, userRow: nil), sequence: 22, epoch: "fixture-epoch")
        work.reduce(.callStarted("late", "Read", operation: nil), sequence: 23, epoch: "fixture-epoch")
        XCTAssertEqual(work.phase, .complete)
    }

    func testASucceededRowWearsNoMark() {
        let presence = PresenceStore(persistHistory: false)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "c-ok", prompt: "Read the notes",
                                          submission: nil, legacy: true)
        let read = ActivityWork.operation(name: "read_file", args: ["path": "notes.md"])
        presence.updateWork(id) { work in
            work.reduce(.start)
            work.reduce(.callStarted("r1", read.label, operation: read))
            work.reduce(.callFinished("r1", read.label, .init(verdict: .succeeded), wire: true, operation: read))
            work.reduce(.ending(.complete, userRow: nil))
        }
        XCTAssertNil(presence.activity(id)?.rowStatusMark)
    }

    func testTwoWritersForOneKeyBothRunButOnlyACurrentOneMayCommit() async {
        let queue = NarrationQueue(capacity: 2)
        var started: [String] = [], committed: [String] = []
        var release = false
        for name in ["old", "new"] {
            queue.enqueue(key: "r/summary", priority: { .finalFocus }) {
                started.append(name)
                let scope = queue.scope
                while !release && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                if queue.canCommit(scope: scope) { committed.append(name) }
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(started, ["old", "new"], "no per-key blocking: protected tests observe both in flight")
        queue.cancel(key: "r/summary")
        release = true
        _ = await queue.drain(until: .now + .seconds(2))
        XCTAssertEqual(committed, [], "a cancelled writer never commits")
    }

    func testDeadlineReturnsEvenWhenTheModelCallIgnoresCancellation() async {
        let began = ContinuousClock.now
        let text = await NarrationDeadline.run(seconds: 0.2) {
            // A call that never looks at cancellation and outlives the deadline.
            await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { done.resume(returning: "late") }
            }
        }
        XCTAssertNil(text)
        XCTAssertLessThan(began.duration(to: .now), .seconds(1), "the caller is not held by the uncooperative call")
    }

    func testDeadlineReturnsAtOnceWhenTheCallerIsCancelled() async {
        let began = ContinuousClock.now
        let task = Task { await NarrationDeadline.run(seconds: 30) {
            await withCheckedContinuation { (done: CheckedContinuation<String?, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { done.resume(returning: "late") }
            }
        } }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let text = await task.value
        XCTAssertNil(text)
        XCTAssertLessThan(began.duration(to: .now), .seconds(1))
    }

    func testAFastCallReturnsItsAnswer() async {
        let text = await NarrationDeadline.run(seconds: 5) { "Checking iCloud events" }
        XCTAssertEqual(text, "Checking iCloud events")
    }

    func testAnAnswerThatBeatsTheWaiterIsNotLost() async {
        for _ in 0..<200 {
            let text = await NarrationDeadline.run(seconds: 5) { "instant" }
            XCTAssertEqual(text, "instant")
        }
    }
}

// MARK: - Replay of frames captured from a real (disposable) Hermes 1.0.4 host

/// `HostCapture.sessionFrames` is the session-scoped part of a real turn
/// (read_file, a 4 s model pause, terminal, final text) captured from a
/// disposable host with a scripted local model. Event types, order, sequence
/// markers, timing and the presence/value of running are retained. Payloads
/// are allowlisted and content/identifiers are synthetic; the harness issues
/// its own session/admission/epoch/sequence. No raw capture is embedded here.
/// Evidence of event ordering, not a byte-identical trace, real model or device.
@MainActor
final class ActivityHostCaptureReplayTests: XCTestCase {
    func testLiveStatusNeverGoesIdleDuringARealTurnAndClosesAtTheEnd() async throws {
        try await replay(injectIdleInGap: false)
    }

    /// SYNTHETIC variation, not host output: the same real frames with one
    /// extra `session.info running:false` placed in the real 4 s gap between
    /// the two tools. The capture itself contains no mid-turn idle report, so
    /// this is the only check here that exercises the false-idle guards.
    func testASyntheticIdleReportInTheRealToolGapDoesNotEndTheRun() async throws {
        try await replay(injectIdleInGap: true)
    }

    func testForeignSessionToolStartCannotReopenLocalActivity() async {
        let harness = await ActivityTemporalBaselineTests.Harness(
            writer: ActivityTemporalBaselineTests.StubWriter())
        await harness.send(harness.event("message.start", ["turn_id": "fixture-turn"]))
        await harness.send(harness.event("session.info", ["running": false]))
        let before = harness.presence.activities.first?.work?.phase
        let frame = harness.toolStart("foreign-call", "read_file", ["path": "notes.txt"])
        var foreign = frame.event
        foreign["session_id"] = "fixture-other-session"
        harness.chat.handleEvent(foreign)
        await harness.settleEngine()
        XCTAssertEqual(harness.presence.activities.first?.work?.phase, before)
        XCTAssertFalse(harness.presence.activities.first?.work?.calls.contains(where: {
            $0.id == "foreign-call"
        }) ?? false)
    }

    func testReplayFixtureContainsOnlyAllowlistedPayloadKeys() throws {
        let frames = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(HostCapture.sessionFrames.utf8)) as? [[String: Any]])
        let permitted: [String: Set<String>] = [
            "notification.show": [],
            "session.info": ["authority_epoch", "execution_generation", "revision", "running", "queue_held",
                             "stored_session_id", "pending", "desktop_protocol", "model", "provider"],
            "message.start": ["turn_id"], "agent.step": ["iteration"], "thinking.delta": ["text"],
            "sessions.changed": ["profiles", "changes", "broadcast_id"], "tool.generating": ["name"],
            "tool.start": ["tool_id", "tool_call_id", "name", "tool_name", "args"],
            "tool.complete": ["tool_id", "tool_call_id", "name", "tool_name", "args", "is_error", "result", "duration_s"],
            "session.usage": ["input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens",
                              "prompt_tokens", "completion_tokens", "total_tokens", "reasoning_tokens", "api_calls",
                              "last_prompt_tokens", "context_tokens", "context_length", "config_context_length",
                              "compression_count", "avg_latency_s", "tokens_per_s", "last_turn_tokens",
                              "active_subagents", "usage"],
            "platforms.changed": [], "message.delta": ["segment", "offset", "text", "turn_id"],
            "message.complete": ["text", "content", "admission_id", "outcome", "status", "persisted_turn"]
        ]
        for frame in frames {
            let type = try XCTUnwrap(frame["type"] as? String)
            let keys = try XCTUnwrap(permitted[type])
            let payload = try XCTUnwrap(frame["payload"] as? [String: Any])
            XCTAssertTrue(Set(payload.keys).isSubset(of: keys), "unexpected fixture fields in \(type)")
        }
        let raw = HostCapture.sessionFrames
        for prohibited in ["system_prompt", "credential_hint", "launch_request", "/Users/", "/home/",
                           ".hermes/", "AGENTS.md", "available_skills"] {
            XCTAssertFalse(raw.contains(prohibited), "private runtime material in replay fixture")
        }
    }

    private func replay(injectIdleInGap: Bool) async throws {
        let frames = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(HostCapture.sessionFrames.utf8)) as? [[String: Any]])
        let harness = await ActivityTemporalBaselineTests.Harness(
            writer: ActivityTemporalBaselineTests.StubWriter(), prompt: "Read notes.txt then run a command")
        var previous: Double?
        var sawIdleRunningFalse = false
        var completed = false
        var idleInjected = false
        var resumed = false
        for frame in frames {
            let type = try XCTUnwrap(frame["type"] as? String)
            guard type != "notification.show" else { continue }
            let at = try XCTUnwrap(frame["t_ms"] as? Double)
            if let previous, at > previous { try await Task.sleep(for: .milliseconds(min(at - previous, 4500))) }
            previous = at
            let payload = frame["payload"] as? [String: Any] ?? [:]
            if type == "session.info", payload["running"] as? Bool == false, !completed { sawIdleRunningFalse = true }
            await harness.send(harness.event(type, payload))
            if injectIdleInGap, type == "session.usage", at < 2000 {
                await harness.send(harness.event("session.info", ["running": false]))
                // A bare idle is not an ending: the status line holds, and the
                // record is unconfirmed (not complete) until work resumes.
                XCTAssertNotEqual(harness.presence.state, .idle, "synthetic idle ended the live status")
                let phase = harness.presence.activities.first?.work?.phase
                XCTAssertTrue(phase == .unknown || phase == .running, "idle must not complete the record: \(String(describing: phase))")
                idleInjected = true
            }
            if idleInjected, type == "tool.start" { resumed = true }
            if type == "message.complete" { completed = true }
            if !completed {
                XCTAssertNotEqual(harness.presence.state, .idle, "idle flash after \(type) at \(at) ms")
                // After a synthetic idle the record may be unconfirmed until a
                // tool starts again; in every other case it stays open.
                if !idleInjected || resumed {
                    XCTAssertEqual(harness.presence.activities.first?.work?.phase.open, true,
                                   "record closed early after \(type) at \(at) ms")
                }
            }
        }
        XCTAssertTrue(sawIdleRunningFalse, "the capture must include the host's early running:false")
        XCTAssertTrue(completed)
        if injectIdleInGap { XCTAssertTrue(resumed, "the run must resume after the idle report") }
        XCTAssertEqual(harness.presence.activities.first?.work?.phase.open, false)
        XCTAssertEqual(harness.presence.activities.first?.work?.phase, .complete)
        XCTAssertEqual(harness.presence.activities.first?.work?.calls.count, 2)
    }
}

enum HostCapture {
    static let sessionFrames = #"""
[
  {
    "t_ms": -272.1,
    "type": "notification.show",
    "seq": 1,
    "payload": {}
  },
  {
    "t_ms": 12.6,
    "type": "session.info",
    "seq": 2,
    "payload": {
      "authority_epoch": 1,
      "execution_generation": 0,
      "revision": 0,
      "running": false,
      "queue_held": false,
      "stored_session_id": "fixture-stored-session",
      "pending": [
        {
          "sequence": 1,
          "authority_epoch": 1,
          "execution_generation": null,
          "admission_id": "fixture-admission",
          "input_id": "fixture-input",
          "ref": {
            "profile_id": "fixture-profile",
            "session_id": "fixture-stored-session"
          },
          "status": "queued",
          "outcome": null,
          "text": "Read notes.txt then run a command",
          "controls": [],
          "steering": false,
          "automation": false,
          "client": null,
          "display_kind": null
        }
      ],
      "desktop_protocol": "hermes-gateway-v1"
    }
  },
  {
    "t_ms": 27.6,
    "type": "message.start",
    "seq": 3,
    "payload": {
      "turn_id": "fixture-turn"
    }
  },
  {
    "t_ms": 30.7,
    "type": "session.info",
    "seq": 4,
    "payload": {
      "authority_epoch": 1,
      "execution_generation": 1,
      "revision": 0,
      "running": true,
      "queue_held": false,
      "stored_session_id": "fixture-stored-session",
      "pending": [
        {
          "sequence": 1,
          "authority_epoch": 1,
          "execution_generation": 1,
          "admission_id": "fixture-admission",
          "input_id": "fixture-input",
          "ref": {
            "profile_id": "fixture-profile",
            "session_id": "fixture-stored-session"
          },
          "status": "started",
          "outcome": null,
          "text": "Read notes.txt then run a command",
          "controls": [],
          "steering": false,
          "automation": false,
          "client": null,
          "display_kind": null
        }
      ],
      "desktop_protocol": "hermes-gateway-v1"
    }
  },
  {
    "t_ms": 1308.2,
    "type": "agent.step",
    "seq": 5,
    "payload": {
      "iteration": 1
    }
  },
  {
    "t_ms": 1308.3,
    "type": "session.info",
    "seq": 6,
    "payload": {
      "execution_generation": 1,
      "revision": 0,
      "desktop_protocol": "hermes-gateway-v1",
      "model": "fixture-model",
      "provider": "custom"
    }
  },
  {
    "t_ms": 1311.9,
    "type": "thinking.delta",
    "seq": 7,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 1508.7,
    "type": "sessions.changed",
    "seq": null,
    "payload": {
      "profiles": [
        "fixture-profile"
      ],
      "changes": [],
      "broadcast_id": "fixture-broadcast-1"
    }
  },
  {
    "t_ms": 1653.7,
    "type": "thinking.delta",
    "seq": 8,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 1653.9,
    "type": "tool.generating",
    "seq": 9,
    "payload": {
      "name": "read_file"
    }
  },
  {
    "t_ms": 1655.8,
    "type": "thinking.delta",
    "seq": 10,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 1679.8,
    "type": "tool.start",
    "seq": 11,
    "payload": {
      "tool_id": "fixture-read",
      "tool_call_id": "fixture-read",
      "name": "read_file",
      "tool_name": "read_file",
      "args": {
        "path": "notes.txt"
      }
    }
  },
  {
    "t_ms": 1768.9,
    "type": "tool.complete",
    "seq": 12,
    "payload": {
      "tool_id": "fixture-read",
      "tool_call_id": "fixture-read",
      "name": "read_file",
      "tool_name": "read_file",
      "args": {
        "path": "notes.txt"
      },
      "is_error": false,
      "result": "{\"content\":\"Fixture notes.\",\"total_lines\":1,\"file_size\":14,\"truncated\":false,\"is_binary\":false,\"is_image\":false,\"not_found\":false}",
      "duration_s": 0.09152449999237433
    }
  },
  {
    "t_ms": 1770.2,
    "type": "agent.step",
    "seq": 13,
    "payload": {
      "iteration": 2
    }
  },
  {
    "t_ms": 1772.7,
    "type": "session.usage",
    "seq": 14,
    "payload": {
      "input_tokens": 100,
      "output_tokens": 10,
      "cache_read_tokens": 0,
      "cache_write_tokens": 0,
      "prompt_tokens": 100,
      "completion_tokens": 10,
      "total_tokens": 110,
      "reasoning_tokens": 0,
      "api_calls": 1,
      "last_prompt_tokens": 100,
      "context_tokens": 185,
      "context_length": 256000,
      "compression_count": 0,
      "avg_latency_s": 0.34,
      "tokens_per_s": 29.11,
      "last_turn_tokens": 10,
      "active_subagents": 0,
      "usage": {
        "input": 100,
        "output": 10,
        "reasoning": 0,
        "prompt": 100,
        "completion": 10,
        "total": 110,
        "calls": 1,
        "context_used": 100,
        "context_max": 256000,
        "context_percent": 0,
        "compressions": 0,
        "avg_latency_s": 0.3,
        "avg_tps": 29.1,
        "active_subagents": 0,
        "model": "fixture-model"
      }
    }
  },
  {
    "t_ms": 1775.9,
    "type": "thinking.delta",
    "seq": 15,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 2082.9,
    "type": "platforms.changed",
    "seq": null,
    "payload": {}
  },
  {
    "t_ms": 3771.4,
    "type": "sessions.changed",
    "seq": null,
    "payload": {
      "profiles": [
        "fixture-profile"
      ],
      "changes": [],
      "broadcast_id": "fixture-broadcast-2"
    }
  },
  {
    "t_ms": 5857.8,
    "type": "thinking.delta",
    "seq": 16,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 5857.9,
    "type": "tool.generating",
    "seq": 17,
    "payload": {
      "name": "terminal"
    }
  },
  {
    "t_ms": 5858.3,
    "type": "thinking.delta",
    "seq": 18,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 5908.8,
    "type": "tool.start",
    "seq": 19,
    "payload": {
      "tool_id": "fixture-shell",
      "tool_call_id": "fixture-shell",
      "name": "terminal",
      "tool_name": "terminal",
      "args": {
        "command": "printf fixture"
      }
    }
  },
  {
    "t_ms": 5969.2,
    "type": "tool.complete",
    "seq": 20,
    "payload": {
      "tool_id": "fixture-shell",
      "tool_call_id": "fixture-shell",
      "name": "terminal",
      "tool_name": "terminal",
      "args": {
        "command": "printf fixture"
      },
      "is_error": false,
      "result": "{\"output\":\"fixture\",\"exit_code\":0,\"error\":null}",
      "duration_s": 0.06045474999700673
    }
  },
  {
    "t_ms": 5971.6,
    "type": "agent.step",
    "seq": 21,
    "payload": {
      "iteration": 3
    }
  },
  {
    "t_ms": 5971.8,
    "type": "session.usage",
    "seq": 22,
    "payload": {
      "input_tokens": 200,
      "output_tokens": 20,
      "cache_read_tokens": 0,
      "cache_write_tokens": 0,
      "prompt_tokens": 200,
      "completion_tokens": 20,
      "total_tokens": 220,
      "reasoning_tokens": 0,
      "api_calls": 2,
      "last_prompt_tokens": 100,
      "context_tokens": 311,
      "context_length": 256000,
      "compression_count": 0,
      "avg_latency_s": 2.21,
      "tokens_per_s": 4.52,
      "last_turn_tokens": 20,
      "active_subagents": 0,
      "usage": {
        "input": 200,
        "output": 20,
        "reasoning": 0,
        "prompt": 200,
        "completion": 20,
        "total": 220,
        "calls": 2,
        "context_used": 100,
        "context_max": 256000,
        "context_percent": 0,
        "compressions": 0,
        "avg_latency_s": 2.2,
        "avg_tps": 4.5,
        "active_subagents": 0,
        "model": "fixture-model"
      }
    }
  },
  {
    "t_ms": 5972,
    "type": "thinking.delta",
    "seq": 23,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 5978.4,
    "type": "thinking.delta",
    "seq": 24,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 5979.1,
    "type": "message.delta",
    "seq": 25,
    "payload": {
      "segment": 0,
      "offset": 0,
      "text": "Done.",
      "turn_id": "fixture-turn"
    }
  },
  {
    "t_ms": 5979.6,
    "type": "thinking.delta",
    "seq": 26,
    "payload": {
      "text": "Fixture reasoning."
    }
  },
  {
    "t_ms": 5989.5,
    "type": "session.usage",
    "seq": 27,
    "payload": {
      "input_tokens": 300,
      "output_tokens": 30,
      "cache_read_tokens": 0,
      "cache_write_tokens": 0,
      "prompt_tokens": 300,
      "completion_tokens": 30,
      "total_tokens": 330,
      "reasoning_tokens": 0,
      "api_calls": 3,
      "last_prompt_tokens": 100,
      "context_tokens": 350,
      "context_length": 256000,
      "compression_count": 0,
      "avg_latency_s": 1.48,
      "tokens_per_s": 6.77,
      "last_turn_tokens": 30,
      "active_subagents": 0,
      "usage": {
        "input": 300,
        "output": 30,
        "reasoning": 0,
        "prompt": 300,
        "completion": 30,
        "total": 330,
        "calls": 3,
        "context_used": 100,
        "context_max": 256000,
        "context_percent": 0,
        "compressions": 0,
        "avg_latency_s": 1.5,
        "avg_tps": 6.8,
        "active_subagents": 0,
        "model": "fixture-model"
      }
    }
  },
  {
    "t_ms": 5990.7,
    "type": "session.info",
    "seq": 28,
    "payload": {
      "desktop_protocol": "hermes-gateway-v1",
      "model": "fixture-model",
      "provider": "custom"
    }
  },
  {
    "t_ms": 6019,
    "type": "session.info",
    "seq": 29,
    "payload": {
      "execution_generation": 1,
      "revision": 0,
      "desktop_protocol": "hermes-gateway-v1",
      "model": "fixture-model",
      "provider": "custom"
    }
  },
  {
    "t_ms": 6049.3,
    "type": "message.complete",
    "seq": 30,
    "payload": {
      "text": "Done.",
      "content": "Done.",
      "admission_id": "fixture-admission",
      "outcome": "completed",
      "status": "complete",
      "persisted_turn": {
        "row_ids": [
          1,
          2,
          3,
          4,
          5,
          6
        ],
        "complete": true,
        "user_row_id": 1,
        "user_row_ids": [
          1
        ],
        "final_assistant_row_id": 6,
        "submission_id": "fixture-submission"
      }
    }
  },
  {
    "t_ms": 6051.8,
    "type": "session.info",
    "seq": 31,
    "payload": {
      "authority_epoch": 1,
      "execution_generation": 1,
      "revision": 1,
      "running": false,
      "queue_held": false,
      "stored_session_id": "fixture-stored-session",
      "pending": [],
      "desktop_protocol": "hermes-gateway-v1"
    }
  },
  {
    "t_ms": 6057.9,
    "type": "sessions.changed",
    "seq": null,
    "payload": {
      "profiles": [
        "fixture-profile"
      ],
      "changes": [],
      "broadcast_id": "fixture-broadcast-3"
    }
  },
  {
    "t_ms": 8879.4,
    "type": "platforms.changed",
    "seq": null,
    "payload": {}
  }
]
"""#
}
