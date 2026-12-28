import Foundation
import Testing
@testable import Hermes

@Suite("Compaction presentation")
@MainActor
struct CompactionPresentationTests {
    @Test("The composer follows this conversation's reported model")
    func composerModelFollowsSessionInfo() {
        let h = ChatHarness()
        #expect(h.chat.composerPlaceholder == "Message")
        h.chat.handleEvent(["type": "session.info", "session_id": "rt", "payload": ["model": "claude-opus-5-5"]])
        #expect(h.chat.composerPlaceholder == "Message Opus 5.5")
        h.chat.handleEvent(["type": "session.info", "session_id": "other", "payload": ["model": "gpt-5"]])
        #expect(h.chat.composerPlaceholder == "Message Opus 5.5")
        h.chat.detach()
        #expect(h.chat.composerPlaceholder == "Message")
    }

    @Test("Switching immediately restores the model for each known conversation")
    func modelReturnsImmediatelyOnSwitch() {
        let h = ChatHarness()
        h.chat.switchForLayoutTest(to: "model-a")
        h.chat.handleEvent(["type": "session.info", "session_id": "model-a", "payload": ["model": "claude-opus-5-5"]])
        #expect(h.chat.composerPlaceholder == "Message Opus 5.5")
        h.chat.switchForLayoutTest(to: "model-b")
        #expect(h.chat.composerPlaceholder == "Message")
        h.chat.handleEvent(["type": "session.info", "session_id": "model-b", "payload": ["model": "gpt-5"]])
        let modelB = h.chat.composerPlaceholder
        #expect(modelB != "Message" && modelB != "Message Opus 5.5")
        h.chat.switchForLayoutTest(to: "model-a")
        #expect(h.chat.composerPlaceholder == "Message Opus 5.5")
        h.chat.switchForLayoutTest(to: "model-b")
        #expect(h.chat.composerPlaceholder == modelB)
    }

    @Test("Manual compact shows the paper orbit until the request ends")
    func manualCompactPresentation() async throws {
        let h = ChatHarness()
        h.gateway.canonical = true
        h.chat.attachForSubmissionTest()
        h.gateway.holding = true
        let target = try #require(h.chat.controlTarget)
        let request = Task {
            try await h.chat.withManualCompaction(in: target) {
                try await h.gateway.call("test.compact")
                return HermesChat.ControlResult.changed
            }
        }
        for _ in 0..<100 where !h.gateway.isHeld { await Task.yield() }
        #expect(h.gateway.isHeld)
        #expect(h.presence.statusLine == LiveStatus.collectingThoughts)
        #expect(h.presence.videoResource == LiveStatus.paperOrbit)
        h.gateway.failure = HermesChat.ControlFailure.unavailable
        h.gateway.release()
        _ = try? await request.value
        #expect(h.presence.liveStep != LiveStatus.collectingThoughts)
    }

    @Test("Manual compact clears on success and a detached chat does not inherit it")
    func manualCompactCleanup() async throws {
        let h = ChatHarness()
        h.gateway.canonical = true
        h.chat.attachForSubmissionTest()
        let target = try #require(h.chat.controlTarget)
        let result = try await h.chat.withManualCompaction(in: target) {
            #expect(h.presence.liveStep == LiveStatus.collectingThoughts)
            return .changed
        }
        #expect(result == .changed)
        #expect(h.presence.liveStep == nil)

        h.gateway.holding = true
        let request = Task {
            try await h.chat.withManualCompaction(in: target) {
                _ = try await h.gateway.call("test.compact")
                return .changed
            }
        }
        for _ in 0..<100 where !h.gateway.isHeld { await Task.yield() }
        #expect(h.gateway.isHeld)
        h.chat.detach()
        #expect(h.presence.liveStep != LiveStatus.collectingThoughts)
        h.gateway.release()
        _ = try await request.value
        #expect(h.presence.liveStep != LiveStatus.collectingThoughts)
    }

    private func status(_ kind: String, session: String = "rt", text: String = "Host status") -> [String: Any] {
        ["type": "status.update", "session_id": session, "payload": ["kind": kind, "text": text]]
    }

    @Test func typedProgressSelectsPaperOrbitUntilCompacted() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "session_id": "rt"])
        h.chat.handleEvent(status("compacting"))
        #expect(h.presence.statusLine == "Collecting my thoughts…")
        #expect(h.presence.videoResource == "coco-paper-orbit-loop-pages")
        h.chat.handleEvent(status("compacting", text: "Heartbeat"))
        #expect(h.presence.statusLine == "Collecting my thoughts…")
        h.chat.handleEvent(status("compacted"))
        #expect(h.presence.statusLine == "Thinking")
        #expect(h.presence.videoResource == "Work")
    }

    @Test func replyAndTurnEndClearCompactionWithoutACompletionStatus() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "session_id": "rt"])
        h.chat.handleEvent(status("compacting"))
        h.chat.handleEvent(["type": "message.delta", "session_id": "rt", "payload": ["text": "Here’s the answer."]])
        #expect(h.presence.statusLine == LiveStatus.responding)
        h.chat.handleEvent(status("compacting"))
        h.chat.handleEvent(["type": "message.complete", "session_id": "rt", "payload": ["text": "Here’s the answer."]])
        #expect(h.presence.liveStep == nil)
        #expect(h.presence.videoResource != LiveStatus.paperOrbit)
    }

    @Test func toolStartEndsPaperOrbitWhenCompletionStatusWasLost() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "session_id": "rt"])
        h.chat.handleEvent(status("compacting"))
        #expect(h.presence.videoResource == LiveStatus.paperOrbit)
        h.chat.handleEvent(["type": "tool.start", "session_id": "rt", "payload": ["tool_id": "call", "name": "read_file"]])
        #expect(h.presence.videoResource != LiveStatus.paperOrbit)
        #expect(h.presence.liveStep != LiveStatus.collectingThoughts)
    }

    @Test func legacyCompactionReturnsToIdleOnReadyStatus() {
        let h = ChatHarness()
        h.chat.handleEvent(status("compressing"))
        #expect(h.presence.videoResource == LiveStatus.paperOrbit)
        h.chat.handleEvent(status("status", text: "ready"))
        #expect(h.presence.liveStep == nil)
        #expect(h.presence.videoResource != LiveStatus.paperOrbit)
    }

    @Test func detachClearsAnUnsettledCompaction() {
        let h = ChatHarness()
        h.chat.handleEvent(status("compacting"))
        #expect(h.presence.videoResource == LiveStatus.paperOrbit)
        h.chat.detach()
        #expect(h.presence.liveStep == nil)
        #expect(h.presence.videoResource != LiveStatus.paperOrbit)
    }

    @Test func parkedRunKeepsItsOwnCompactionPhaseUntilItResumesWork() {
        var run = BackgroundRun(cacheID: "cache", storedKey: "stored", runtimeID: "rt",
                                activityID: nil, startedAt: nil, tools: [], base: .thinking,
                                delegation: DelegationLedger(), now: Date())
        run.apply(status("compacting", session: "other"), now: Date())
        #expect(run.line() == "Thinking")
        run.apply(status("compacting"), now: Date())
        #expect(run.line() == "Collecting my thoughts…")
        run.apply(["type": "reasoning.delta", "session_id": "rt"], now: Date())
        #expect(run.line() == "Thinking")
    }

    @Test func paperOrbitIsBundledWithTheApp() {
        #expect(Bundle.main.url(forResource: LiveStatus.paperOrbit, withExtension: "mp4") != nil)
    }

    @Test func unrelatedStatusesCannotTriggerThePaperOrbit() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "session_id": "rt"])
        h.chat.handleEvent(status("compacting", session: "other"))
        h.chat.handleEvent(status("lifecycle", text: "Compacting context"))
        #expect(h.presence.videoResource == "Work")
        #expect(h.presence.statusLine == "Thinking")
    }
}
