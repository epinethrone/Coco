import Foundation
import Testing
@testable import Hermes

/// A writer that answers with a fixed, valid line and counts how often it
/// was asked. Used to prove the narrator starts early and does not ask again
/// for the same purpose.
private actor ScriptedWriter: ActivityWriter {
    private(set) var calls = 0
    private var answer: String?

    func setAnswer(_ text: String?) { answer = text }

    func write(_ brief: ActivityBrief) async -> String? {
        calls += 1
        return answer
    }
}

@MainActor
@Suite(.serialized)
struct ActivityFidelityTests {
    @Test func compactActivityRequests() {
        let cases = ["How’s the weather today?": "Check today’s weather",
                     "Check if I have anything to do on Friday and if there are movies": "Check Friday’s schedule and find movies",
                     "I’m just testing some stuff": "Run a quick test",
                     "Can you tell me how to sync my calendar?": "Explain how to sync my calendar"]
        for (prompt, expected) in cases {
            #expect(WorkNarration.deterministicTitle(intent: ActivityWork.intentTitle(prompt), plan: nil) == expected)
        }
    }
    private func tool(_ name: String, _ args: [String: String] = [:], host: String? = nil, progress: String? = nil) -> LiveTool {
        LiveTool(id: UUID().uuidString, name: name, args: args, context: nil, hostLabel: host, progress: progress)
    }

    private func status(_ tools: [LiveTool], base: LiveStatus.Base = .thinking, summary: String? = nil) -> String? {
        LiveStatus.line(tools: tools, subagents: 0, base: base, stopping: false, turnActive: true, summary: summary)
    }

    @Test func systemCheckCommandsGetSpecificPhrases() {
        #expect(status([tool("terminal", ["command": "uname -a"])]) == "Checking system details")
        #expect(status([tool("terminal", ["command": "uptime"])]) == "Checking uptime")
        #expect(status([tool("terminal", ["command": "sw_vers"])]) == "Checking software version")
        #expect(status([tool("terminal", ["command": "uname -m"])]) == "Checking system architecture")
        #expect(status([tool("terminal", ["command": "sysctl -n hw.memsize"])]) == "Checking memory")
        #expect(status([tool("terminal", ["command": "free -h"])]) == "Checking memory")
        #expect(status([tool("terminal", ["command": "uname -a && uptime && sw_vers"])]) == "Checking system details")
    }

    @Test func hostDescriptionWinsAndMechanicalLabelFallsBack() {
        #expect(status([tool("terminal", ["command": "uptime"], host: "Checking the Mac settings")]) == "Checking the Mac settings")
        #expect(status([tool("terminal", ["command": "uptime"], host: "Terminal · Run")]) == "Checking uptime")
    }

    @Test func aLiveCallBeatsTheTaskSummary() {
        #expect(status([tool("read_file", ["path": "/x/Chat.swift"])], summary: "Reviewing the composer") == "Reading Chat.swift")
        #expect(status([tool("terminal", ["command": "uptime"])], summary: "Reviewing the composer") == "Checking uptime")
    }

    @Test func writingGetsItsOwnLine() {
        #expect(status([], base: .writing) == "is responding")
    }

    @Test func specificLineIsImmediateAndThinkingHasABreath() {
        var hold = StatusHold()
        let start = Date()
        #expect(hold.offer("Checking uptime", now: start) == .show)
        guard case .wait(let remaining) = hold.offer("Thinking", now: start.addingTimeInterval(0.1)) else {
            Issue.record("Thinking should wait, got a show")
            return
        }
        #expect(abs(remaining - (StatusHold.genericSettle - 0.1)) < 0.02)
        #expect(hold.offer("Thinking", now: start.addingTimeInterval(StatusHold.genericSettle + 0.1)) == .show)
    }

    @Test func compactPillRejectsOutcomeClaimsAndUnsafeMetadata() {
        #expect(LiveStatus.compactOperation("Checking memory") == "Checking memory")
        #expect(LiveStatus.compactOperation("Reading Layout.swift") == "Reading Layout.swift")
        #expect(LiveStatus.compactOperation("Testing completed work") == nil)
        #expect(LiveStatus.compactOperation("Reading /private/file") == nil)
        #expect(LiveStatus.compactOperation("Looking through many files") == nil)
        #expect(LiveStatus.compactOperation("Read the file") == nil)
        #expect(LiveStatus.compactOperation("Reviewing phase 2") == nil)
    }

    @Test func hostMetadataRejectsPathsAndCommands() {
        #expect(ActivityText.statusMetadata("Checking the Mac settings") != nil)
        #expect(ActivityText.statusMetadata("Checking /System/Library/Apple") == nil)
        #expect(ActivityText.statusMetadata("ls -la") == nil)
        #expect(ActivityText.accept("Uptime is 5 minutes") == nil)
    }

    @Test func narratorAsksOnTheFirstOperationAndNotAgain() async throws {
        let writer = ScriptedWriter()
        await writer.setAnswer("Checking uptime")
        let narrator = ActivityNarrator(writer: writer)
        narrator.begin(conversation: "c1", turn: "t1")

        let brief = ActivityBrief(goal: "Check the Mac", steps: ["Checking uptime"], request: nil)
        narrator.note(brief, newOperation: true)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await writer.calls == 1)
        #expect(narrator.current?.text == "Checking uptime")

        // A second operation of the same purpose must not re-ask.
        narrator.note(brief, newOperation: true)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await writer.calls == 1)
    }

    @Test func narratorAsksAgainWhenThePurposeChanges() async throws {
        let writer = ScriptedWriter()
        await writer.setAnswer("Checking uptime")
        let narrator = ActivityNarrator(writer: writer)
        narrator.begin(conversation: "c2", turn: "t2")

        narrator.note(ActivityBrief(goal: "Check the Mac", steps: ["Checking uptime"], request: nil), newOperation: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await writer.calls == 1)

        narrator.note(ActivityBrief(goal: "Read the project files", steps: ["Reading Chat.swift"], request: nil), newOperation: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await writer.calls == 2)
        #expect(narrator.current?.text == "Checking uptime")
    }

    /// The six-operation system check seen on the device: every call is its
    /// own step, named for what it does, shown on the status line while it
    /// runs, and none is lost, merged or invented when the turn ends.
    @Test func sixSequentialOperationsKeepSixTruthfulSteps() async {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        let commands = ["uname -a", "uptime", "sw_vers", "uname -m", "sysctl -n hw.memsize", "free -h"]
        let phrases = ["Checking system details", "Checking uptime", "Checking software version",
                       "Checking system architecture", "Checking memory", "Checking memory"]
        for (index, command) in commands.enumerated() {
            let id = "t\(index)"
            h.chat.handleEvent(["type": "tool.start",
                                "payload": ["name": "terminal", "tool_id": id, "args": ["command": command]]])
            // The pill dwells on each specific line for StatusHold's
            // minimum (checkpoint 4, A3), so a phrase lands after the
            // dwell, not in the same instant its call starts. Wait
            // deterministically for THIS phrase while its call is still
            // running — the assertion is unchanged (the running call's
            // phrase is the displayed line), only its timing is the
            // dwell's. A phrase that never lands fails here.
            var landed = false
            for _ in 0..<40 {
                if h.presence.liveStep == phrases[index] { landed = true; break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            #expect(landed, "pill never showed \(phrases[index])")
            h.chat.handleEvent(["type": "tool.complete",
                                "payload": ["name": "terminal", "tool_id": id, "result": ["exit_code": 0]]])
        }
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "All six ran."]])
        let item = h.presence.activities.first
        #expect(item?.steps.count == 6)
        // While a call runs its step carries the working phrase (asserted
        // above via the live step); once it has succeeded, the step is
        // titled by its accomplishment, in past tense.
        #expect(item?.steps.map(\.title) == ["Checked system details", "Checked uptime",
                                             "Checked software version", "Checked system architecture",
                                             "Checked memory", "Checked memory"])
        #expect(item?.steps.map(\.state) == Array(repeating: ProfileStep.StepState.done, count: 6))
        #expect(item?.complete == true)
        #expect(item?.detailStatusText == "Complete")
        // The command text itself never becomes a step title.
        #expect(item?.steps.allSatisfy { !commands.contains($0.title) } == true)
    }

    /// A turn that was cut short must not read as finished: its unfinished
    /// step stays unconfirmed and the host's own word for the ending stands.
    @Test func anInterruptedTurnKeepsItsUnconfirmedStep() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start",
                            "payload": ["name": "terminal", "tool_id": "a", "args": ["command": "uptime"]]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "interrupted"]])
        let item = h.presence.activities.first
        #expect(item?.complete == true)
        #expect(item?.steps.first?.state != .done)
        #expect(item?.detailStatusText != "Complete")
    }
}