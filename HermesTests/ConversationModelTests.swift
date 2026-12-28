import Testing
import Foundation
@testable import Hermes

// MARK: - Segment identity

@Suite("Segment identity: a frame the host sent twice paints once")
struct SegmentIdentityTests {
    private func stamp(_ segment: Int, _ offset: Int? = nil, turn: String = "t1") -> [String: Any] {
        var payload: [String: Any] = ["turn_id": turn, "segment": segment]
        if let offset { payload["offset"] = offset }
        return payload
    }

    private func opened(_ turn: String = "t1") -> TurnLedger {
        var ledger = TurnLedger()
        ledger.begin(["turn_id": turn])
        return ledger
    }

    @Test("A host that does not stamp passes every frame through")
    func unstamped() {
        var ledger = TurnLedger()
        #expect(ledger.admit(delta: ["text": "Hi"], text: "Hi")?.text == "Hi")
        #expect(ledger.admit(delta: ["text": "Hi"], text: "Hi")?.text == "Hi")
    }

    @Test("A replayed delta adds nothing")
    func replay() {
        var ledger = opened()
        #expect(ledger.admit(delta: stamp(0, 0), text: "Hello")?.text == "Hello")
        #expect(ledger.admit(delta: stamp(0, 5), text: " there")?.text == " there")
        #expect(ledger.admit(delta: stamp(0, 0), text: "Hello") == nil)
        #expect(ledger.admit(delta: stamp(0, 5), text: " there") == nil)
    }

    @Test("An overlapping delta keeps only the words not yet seen")
    func overlap() {
        var ledger = opened()
        _ = ledger.admit(delta: stamp(0, 0), text: "Hello")
        #expect(ledger.admit(delta: stamp(0, 3), text: "loXY")?.text == "XY")
    }

    @Test("Offsets count UTF-16 units, as the host does")
    func utf16Offsets() {
        var ledger = opened()
        _ = ledger.admit(delta: stamp(0, 0), text: "Hi 👋")          // 5 units
        #expect(ledger.admit(delta: stamp(0, 5), text: "!")?.text == "!")
        #expect(ledger.admit(delta: stamp(0, 0), text: "Hi 👋") == nil)
    }

    @Test("A later segment without a seal asks the caller to close the one before")
    func crossed() {
        var ledger = opened()
        _ = ledger.admit(delta: stamp(0, 0), text: "First")
        let next = ledger.admit(delta: stamp(1, 0), text: "Second")
        #expect(next?.text == "Second")
        #expect(next?.crossed == true)
    }

    @Test("Frames of some other turn are not this reply")
    func otherTurn() {
        var ledger = opened("t1")
        #expect(ledger.admit(delta: stamp(0, 0, turn: "t2"), text: "Stray") == nil)
        #expect(ledger.seal(stamp(0, turn: "t2"), live: "Stray", hostText: nil, alreadyStreamed: false) == .ignore)
    }

    @Test("A start for the turn that is running is a replay, another turn's start is not")
    func replayedStart() {
        let ledger = opened("t1")
        #expect(ledger.isReplayedStart(["turn_id": "t1"]))
        #expect(!ledger.isReplayedStart(["turn_id": "t2"]))
        #expect(!ledger.isReplayedStart([:]))
        #expect(!TurnLedger().isReplayedStart(["turn_id": "t1"]))
    }
}

@Suite("A turn, segment by segment")
struct TurnLedgerTests {
    private func opened() -> TurnLedger {
        var ledger = TurnLedger()
        ledger.begin(["turn_id": "t1"])
        return ledger
    }
    private let seal0: [String: Any] = ["turn_id": "t1", "segment": 0]

    @Test("A short remark is moved to Activity, and a repeated seal says nothing more")
    func remark() {
        var ledger = opened()
        let first = ledger.seal(seal0, live: "I'll read the file first.", hostText: nil, alreadyStreamed: true)
        #expect(first == .remark("I'll read the file first."))
        #expect(ledger.seal(seal0, live: "I'll read the file first.", hostText: nil, alreadyStreamed: true) == .ignore)
    }

    @Test("A structured seal is progress, not a chat bubble")
    func progressSeal() {
        var ledger = opened()
        let body = "## Findings\n- the host stamps frames\n- the app now reads them"
        #expect(ledger.seal(seal0, live: body, hostText: nil, alreadyStreamed: true) == .remark(body))
    }

    @Test("Words that were already streamed are never taken from the seal's own text")
    func alreadyStreamed() {
        var ledger = opened()
        #expect(ledger.seal(seal0, live: "", hostText: "Words", alreadyStreamed: true) == .ignore)
    }

    @Test("A segment the host sent whole, never streamed, is taken from the seal")
    func neverStreamed() {
        var ledger = opened()
        #expect(ledger.seal(seal0, live: "", hostText: "Words from the host.", alreadyStreamed: false) == .remark("Words from the host."))
    }

    @Test("The same seal twice says nothing more")
    func sameWords() {
        var ledger = opened()
        _ = ledger.seal(seal0, live: "I'll check.", hostText: nil, alreadyStreamed: true)
        #expect(ledger.seal(seal0, live: "I'll   check.\n", hostText: nil, alreadyStreamed: true) == .ignore)
    }

    @Test("A final the host marks as redelivered turns its progress note back into the reply")
    func redeliveredFinal() {
        var ledger = opened()
        let body = "## Findings\n- one\n- two"
        _ = ledger.seal(seal0, live: body, hostText: nil, alreadyStreamed: true)
        #expect(ledger.resolve(final: "## Findings\n- one\n- two\n", live: "", redelivered: true) == .promote(body))
        #expect(ledger.promotedRemarkID == ledger.remarks.last?.id)
        #expect(ledger.resolve(final: "", live: "") == .nothing)
    }

    @Test("Equal words alone are not a redelivery: a model may say the same words twice")
    func equalWordsAreNotReuse() {
        var ledger = opened()
        _ = ledger.seal(seal0, live: "Working on it.", hostText: nil, alreadyStreamed: true)
        #expect(ledger.resolve(final: "Working on it.", live: "") == .show("Working on it."))
        #expect(ledger.promotedRemarkID == nil)
    }

    @Test("A redelivered final that matches no remark is simply the reply")
    func redeliveredWithoutRemark() {
        var ledger = opened()
        _ = ledger.seal(seal0, live: "Working on it.", hostText: nil, alreadyStreamed: true)
        #expect(ledger.resolve(final: "All done.", live: "", redelivered: true) == .show("All done."))
        #expect(ledger.promotedRemarkID == nil)
    }

    @Test("Different words are the reply, trimmed")
    func newFinal() {
        var ledger = opened()
        _ = ledger.seal(seal0, live: "Working on it.", hostText: nil, alreadyStreamed: true)
        #expect(ledger.resolve(final: "\n\nAll done.\n", live: "") == .show("All done."))
    }

    @Test("The streamed words stand in when the host sends no final text")
    func liveWords() {
        var ledger = opened()
        _ = ledger.admit(delta: ["turn_id": "t1", "segment": 0, "offset": 0], text: "Streamed answer.")
        #expect(ledger.resolve(final: "", live: "") == .show("Streamed answer."))
    }

    @Test("Words spoken before a cut-off are kept: the ending does not unsay them")
    func keptWhenCut() {
        var ledger = opened()
        _ = ledger.admit(delta: ["turn_id": "t1", "segment": 0, "offset": 0], text: "Half an ans")
        #expect(ledger.resolve(final: "", live: "Half an ans") == .show("Half an ans"))
    }

    @Test("A turn that ended with only progress notes shows no invented reply")
    func onlyRemarks() {
        var ledger = opened()
        _ = ledger.seal(seal0, live: "Let me check.", hostText: nil, alreadyStreamed: true)
        #expect(ledger.resolve(final: "", live: "") == .nothing)
    }

    @Test("Words that stopped being the answer at a tool call are progress, with no seal needed")
    func impliedSeal() {
        var ledger = opened()
        _ = ledger.admit(delta: ["turn_id": "t1", "segment": 0, "offset": 0], text: "Let me look.")
        #expect(ledger.sealImplied(live: "Let me look.") == .remark("Let me look."))
        // The seal the host sends afterwards, for the same words, adds nothing.
        #expect(ledger.seal(seal0, live: "", hostText: nil, alreadyStreamed: true) == .ignore)
        #expect(ledger.resolve(final: "", live: "") == .nothing)
    }
}

// MARK: - Through the chat handlers

@MainActor
@Suite("A reply through the chat handlers")
struct SegmentedReplyTests {
    private func start(_ h: ChatHarness, turn: String = "t1") {
        h.chat.handleEvent(["type": "message.start", "payload": ["turn_id": turn]])
    }

    private func delta(_ h: ChatHarness, _ text: String, segment: Int = 0, offset: Int, turn: String = "t1") {
        h.chat.handleEvent(["type": "message.delta",
                            "payload": ["text": text, "turn_id": turn, "segment": segment, "offset": offset]])
    }

    private func interim(_ h: ChatHarness, segment: Int, text: String? = nil, streamed: Bool = true, turn: String = "t1") {
        var payload: [String: Any] = ["turn_id": turn, "segment": segment, "already_streamed": streamed]
        if let text { payload["text"] = text }
        h.chat.handleEvent(["type": "message.interim", "payload": payload])
    }

    private func tool(_ h: ChatHarness, id: String = "c1") {
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": id, "name": "read_file"]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": id, "name": "read_file"]])
    }

    /// `reused` is what the host sets when the final IS words it already delivered
    /// (`response_previewed` with `response_reused`); equal text alone never is.
    private func complete(_ h: ChatHarness, text: String?, status: String = "complete", reused: Bool = false) {
        var payload: [String: Any] = ["status": status]
        if let text { payload["text"] = text }
        if reused { payload["response_previewed"] = true; payload["response_reused"] = true }
        h.chat.handleEvent(["type": "message.complete", "payload": payload])
    }

    private func replies(_ h: ChatHarness) -> [String] { h.messages.filter { !$0.isUser }.map(\.text) }

    private func notes(_ h: ChatHarness) -> [String] {
        h.presence.activities.flatMap(\.steps).filter { $0.isNote == true }.map(\.title)
    }

    @Test("A provisional progress note stays out of chat before its final answer")
    func provisionalCommentaryDoesNotFlash() {
        let h = ChatHarness()
        let commentary = "## Checking\n- Reading the report\n- Comparing the result"
        start(h)
        interim(h, segment: 0, text: commentary, streamed: false)
        complete(h, text: "The result is ready.")
        #expect(replies(h) == ["The result is ready."])
        #expect(notes(h) == [commentary])
    }

    @Test("Out-of-order UTF-16 frames recover the contiguous answer without a final snapshot")
    func outOfOrderGapRecovers() {
        let h = ChatHarness()
        start(h)
        delta(h, "!", offset: 5)
        delta(h, "Hi 👋", offset: 0)
        complete(h, text: nil)
        #expect(replies(h) == ["Hi 👋!"])
    }

    @Test("A reused pre-tool answer moves from Activity only on an explicit terminal flag")
    func previewedReusedBeforeTools() {
        let h = ChatHarness()
        let answer = "Already answered."
        start(h)
        interim(h, segment: 0, text: answer, streamed: false)
        tool(h)
        interim(h, segment: 1, text: "Checking one more thing.", streamed: false)
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": answer,
                          "response_previewed": true, "response_reused": true]])
        #expect(replies(h) == [answer])
        #expect(notes(h) == ["Checking one more thing."])
    }

    @Test("Frames the host sends twice paint once")
    func replayedFrames() {
        let h = ChatHarness()
        start(h)
        delta(h, "Hello", offset: 0)
        delta(h, " world", offset: 5)
        delta(h, "Hello", offset: 0)
        delta(h, " world", offset: 5)
        complete(h, text: "Hello world")
        #expect(replies(h) == ["Hello world"])
    }

    @Test("A replayed start does not begin the reply again")
    func replayedStart() {
        let h = ChatHarness()
        start(h)
        delta(h, "Hel", offset: 0)
        start(h)
        delta(h, "lo", offset: 3)
        complete(h, text: nil)
        #expect(replies(h) == ["Hello"])
    }

    @Test("Frames of another turn do not leak into this reply")
    func otherTurn() {
        let h = ChatHarness()
        start(h)
        delta(h, "Mine", offset: 0)
        delta(h, "Stray", offset: 0, turn: "t2")
        complete(h, text: "Mine")
        #expect(replies(h) == ["Mine"])
    }

    @Test("A remark before the tools goes to Activity and the conversation keeps only the answer")
    func remarkToActivity() {
        let h = ChatHarness()
        start(h)
        interim(h, segment: 0, text: "I'll read the file first.", streamed: false)
        tool(h)
        delta(h, "The file says 42, so the answer is 42.", segment: 1, offset: 0)
        complete(h, text: "The file says 42, so the answer is 42.")
        #expect(replies(h) == ["The file says 42, so the answer is 42."])
        #expect(notes(h) == ["I'll read the file first."])
    }

    @Test("A plan sent as progress belongs in Activity, not beside the answer")
    func planIsProgress() {
        let h = ChatHarness()
        let plan = "## Plan\n- read the file\n- fix the bug"
        start(h)
        interim(h, segment: 0, text: plan, streamed: false)
        tool(h)
        delta(h, "Done.", segment: 1, offset: 0)
        complete(h, text: "Done.")
        #expect(replies(h) == ["Done."])
        #expect(notes(h) == [plan])
    }

    @Test("A final that repeats the streamed answer adds no second bubble and leaves no empty one")
    func duplicateFinalLeavesNothing() {
        let h = ChatHarness()
        let plan = "## Plan\n- read the file\n- fix the bug"
        start(h)
        delta(h, plan, offset: 0)
        complete(h, text: plan)
        #expect(replies(h) == [plan])
    }

    @Test("A final the host marks as reused moves the remark back from Activity into the conversation")
    func finalIsTheRemark() {
        let h = ChatHarness()
        start(h)
        delta(h, "Working on it.", offset: 0)
        interim(h, segment: 0)
        tool(h)
        complete(h, text: "Working on it.", reused: true)
        #expect(replies(h) == ["Working on it."])
        #expect(notes(h).isEmpty)
    }

    @Test("The same words said twice are two things: the remark stays in Activity, the reply is in chat")
    func equalWordsWithoutFlag() {
        let h = ChatHarness()
        start(h)
        delta(h, "Working on it.", offset: 0)
        interim(h, segment: 0)
        tool(h)
        complete(h, text: "Working on it.")
        #expect(replies(h) == ["Working on it."])
        #expect(notes(h) == ["Working on it."])
    }

    @Test("Words spoken before the model writes a tool call become progress at once, seal or not")
    func toolGeneratingMakesProgress() {
        let h = ChatHarness()
        start(h)
        delta(h, "Let me look.", offset: 0)
        #expect(h.messages.last?.text == "")                     // unknown opening stays quarantined
        h.chat.handleEvent(["type": "tool.generating", "payload": ["name": "read_file"]])
        #expect(h.messages.last?.text == "")                      // and leave the bubble when the host says it is a tool call
        #expect(notes(h) == ["Let me look."])
        interim(h, segment: 0)                                    // the seal that follows adds nothing
        tool(h)
        complete(h, text: "Done.")
        #expect(replies(h) == ["Done."])
        #expect(notes(h) == ["Let me look."])
    }

    @Test("Tool start without a generating event seals a provisional remark, but replay cannot seal the final answer")
    func toolStartWithoutGenerating() {
        let h = ChatHarness()
        start(h)
        delta(h, "Let me check.", offset: 0)
        #expect(h.messages.last?.text == "")
        tool(h)
        #expect(notes(h) == ["Let me check."])
        delta(h, "Final answer", segment: 1, offset: 0)
        tool(h) // duplicated legacy tool frames must not classify the new segment
        complete(h, text: nil)
        #expect(replies(h) == ["Final answer"])
        #expect(notes(h) == ["Let me check."])
    }

    @Test("A tool boundary cancels the pending first-segment commit before provisional text can be painted")
    func earlyBoundaryCancelsCommit() async throws {
        let h = ChatHarness()
        start(h)
        delta(h, "Checking the report", offset: 0)
        #expect(h.messages.last?.text == "")
        h.chat.handleEvent(["type": "tool.start", "payload": ["tool_id": "c1", "name": "read_file"]])
        try await Task.sleep(for: .milliseconds(500))
        let visibleReplies = replies(h)
        #expect(visibleReplies.allSatisfy { $0.isEmpty }, "Provisional commentary appeared after the scheduled commit was cancelled")
        #expect(notes(h) == ["Checking the report"])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": "c1", "name": "read_file"]])
        complete(h, text: "The report is ready.")
        #expect(replies(h) == ["The report is ready."])
    }

    @Test("A turn of only progress notes answers with nothing, unless it was interrupted")
    func onlyRemarks() {
        let finished = ChatHarness()
        start(finished)
        interim(finished, segment: 0, text: "Let me check.", streamed: false)
        tool(finished)
        complete(finished, text: nil)
        #expect(replies(finished).isEmpty)
        #expect(notes(finished) == ["Let me check."])

        let cut = ChatHarness()
        start(cut)
        interim(cut, segment: 0, text: "Let me check.", streamed: false)
        tool(cut)
        complete(cut, text: nil, status: "interrupted")
        #expect(replies(cut).isEmpty)
        #expect(notes(cut) == ["Let me check."])
    }

    @Test("A segment the host sent whole, never streamed, stays in Activity beside the answer")
    func neverStreamed() {
        let h = ChatHarness()
        let report = "## Result\n- one\n- two"
        start(h)
        interim(h, segment: 0, text: report, streamed: false)
        complete(h, text: "Anything else?")
        #expect(replies(h) == ["Anything else?"])
        #expect(notes(h) == [report])
    }

    @Test("The words a reply carries at its edges are not part of it")
    func edgesTrimmed() {
        let h = ChatHarness()
        start(h)
        delta(h, "\n\nBSD sed rejected the insert.\n\n", offset: 0)
        complete(h, text: "\n\nBSD sed rejected the insert.\n\n")
        #expect(replies(h) == ["BSD sed rejected the insert."])
    }

    @Test("A turn with nothing to say leaves no empty bubble")
    func noEmptyBubble() {
        let h = ChatHarness()
        start(h)
        tool(h)
        complete(h, text: nil)
        #expect(replies(h).allSatisfy { !$0.isEmpty })
    }
}

// MARK: - History reads like the live stream

@MainActor
@Suite("History and the live stream classify the same")
struct TranscriptParityTests {
    private func row(_ role: String, _ text: String, calls: [String] = [], id: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["role": role, "content": text]
        if let id { row["messageId"] = id }
        if !calls.isEmpty {
            row["tool_calls"] = calls.map { ["id": $0, "function": ["name": "read_file", "arguments": "{}"]] as [String: Any] }
        }
        return row
    }

    private func tool(_ id: String) -> [String: Any] { ["role": "tool", "tool_call_id": id, "content": "ok"] }

    private func texts(_ messages: [ChatMessage]) -> [String] { messages.map(\.text) }

    @Test("A remark before tool calls is not in the conversation, the answer is")
    func remarkDropped() {
        let rows = [row("user", "Fix it"),
                    row("assistant", "I'll read the file first.", calls: ["c1"]), tool("c1"),
                    row("assistant", "Fixed: the sign was wrong.")]
        #expect(texts(HermesChat.transcript(from: rows)) == ["Fix it", "Fixed: the sign was wrong."])
    }

    @Test("A structured segment before tool calls is progress too, as it is live")
    func structuredIsProgress() {
        let plan = "## Plan\n- read\n- fix"
        let rows = [row("user", "Fix it"), row("assistant", plan, calls: ["c1"]), tool("c1"), row("assistant", "Done.")]
        #expect(texts(HermesChat.transcript(from: rows)) == ["Fix it", "Done."])
    }

    @Test("A turn that ended with only progress has no reply, however it ended")
    func onlyRemarks() {
        let rows = [row("user", "Look"), row("assistant", "Looking.", calls: ["c1"]), tool("c1"),
                    row("assistant", "Looking closer.", calls: ["c2"]), tool("c2")]
        #expect(texts(HermesChat.transcript(from: rows)) == ["Look"])
    }

    @Test("A reply the host stored beside reused words shows once, as its own row")
    func reusedLineShowsOnce() {
        // The host writes a closing row for every delivered final, even one that
        // is the line it streamed beside a housekeeping tool call.
        let rows = [row("user", "Remember it"), row("assistant", "Noted.", calls: ["c1"]), tool("c1"),
                    row("assistant", "Noted.")]
        #expect(texts(HermesChat.transcript(from: rows)) == ["Remember it", "Noted."])
    }

    @Test("A short answer with no tool calls is an answer")
    func shortAnswer() {
        let rows = [row("user", "Hi"), row("assistant", "Hello!")]
        #expect(texts(HermesChat.transcript(from: rows)) == ["Hi", "Hello!"])
    }

    @Test("Typed reasoning-only content never falls back to the raw text field during history reconciliation")
    func reasoningOnlyContentDoesNotLeak() {
        let rows: [[String: Any]] = [
            ["role": "assistant", "content": [["type": "thinking", "text": "Private scratchpad"]],
             "text": "Private scratchpad"],
            ["role": "assistant", "content": ["type": "reasoning", "text": "Private thought"],
             "text": "Private thought"],
            ["role": "assistant", "content": [["type": "thinking", "text": "Hidden"], ["type": "text", "text": "Visible answer"]],
             "text": "Hidden raw form"],
        ]
        #expect(texts(HermesChat.transcript(from: rows)) == ["Visible answer"])
    }

    @Test("Rows the host wrote for itself never become conversation")
    func internalRows() {
        let rows: [[String: Any]] = [
            ["role": "user", "content": "[internal prompt]", "display_kind": "hidden"],
            ["role": "assistant", "content": "secret", "display_kind": "hidden"],
            ["role": "system", "content": "You are Hermes"],
            row("user", "Hi"),
        ]
        #expect(texts(HermesChat.transcript(from: rows)) == ["Hi"])
    }
}

// MARK: - Markdown

@Suite("Markdown reads as blocks")
struct MarkdownBlockTests {
    private func plain(_ inline: MarkdownInline) -> String { String(inline.text.characters) }

    @Test("A blank reply has no blocks, and the host's edge blank lines are not content")
    func edges() {
        #expect(MarkdownParser.parse("").isEmpty)
        #expect(MarkdownParser.parse("\n\n  \n").isEmpty)
        let blocks = MarkdownParser.parse("\n\nHello **world**\n\n")
        #expect(blocks.count == 1)
        if case .paragraph(let text) = blocks[0] { #expect(plain(text) == "Hello world") } else { Issue.record("not a paragraph") }
    }

    @Test("Composer reply preview uses plain text without changing original Markdown")
    func replyPreview() {
        let raw = "# Title\n\n**Strong** and [a link](https://example.com)\n\n- item\n\n> quoted"
        #expect(MarkdownParser.replyPreview(raw) == "Title Strong and a link item quoted")
        #expect(raw.hasPrefix("# Title"))
        #expect(MarkdownParser.replyPreview("Use \u{0060}#literal\u{0060} and C#") == "Use #literal and C#")
        #expect(MarkdownParser.replyPreview(" \n ") == "")
    }

    @Test("Headings, lists and paragraphs keep their kind and order")
    func structure() {
        let blocks = MarkdownParser.parse("# Title\n\nIntro text.\n\n- a\n- b\n\n1. one\n2. two")
        #expect(blocks.count == 4)
        if case .heading(let level, let text) = blocks[0] { #expect(level == 1); #expect(plain(text) == "Title") } else { Issue.record("heading") }
        if case .paragraph = blocks[1] {} else { Issue.record("paragraph") }
        if case .list(let ordered, _, let items) = blocks[2] { #expect(!ordered); #expect(items.count == 2) } else { Issue.record("bullets") }
        if case .list(let ordered, let start, let items) = blocks[3] { #expect(ordered); #expect(start == 1); #expect(items.count == 2) } else { Issue.record("numbers") }
    }

    @Test("A fenced block keeps its language and its lines")
    func code() {
        let blocks = MarkdownParser.parse("Before\n\n```swift\nlet x = 1\nlet y = 2\n```\n\nAfter")
        #expect(blocks.count == 3)
        if case .code(let language, let text) = blocks[1] {
            #expect(language == "swift")
            #expect(plain(text) == "let x = 1\nlet y = 2")
        } else { Issue.record("code") }
    }

    @Test("A table reads as a table, with its alignments")
    func table() {
        let blocks = MarkdownParser.parse("| Name | Count |\n|:--|--:|\n| a | 1 |\n| b | 2 |")
        #expect(blocks.count == 1)
        if case .table(let table) = blocks[0] {
            #expect(table.header.map(plain) == ["Name", "Count"])
            #expect(table.rows.count == 2)
            #expect(table.rows[1].map(plain) == ["b", "2"])
            #expect(table.alignments == [.leading, .trailing])
        } else { Issue.record("table") }
    }

    @Test("A quote and a rule are blocks of their own")
    func quoteAndRule() {
        let blocks = MarkdownParser.parse("> said so\n\n---\n\nafter")
        #expect(blocks.count == 3)
        if case .quote = blocks[0] {} else { Issue.record("quote") }
        if case .rule = blocks[1] {} else { Issue.record("rule") }
    }

    @Test("A line break inside a paragraph stays a line break")
    func lineBreaks() {
        let blocks = MarkdownParser.parse("line one\nline two")
        #expect(blocks.count == 1)
        if case .paragraph(let text) = blocks[0] { #expect(plain(text) == "line one\nline two") } else { Issue.record("paragraph") }
    }

    @Test("Each run knows where it sits in the text one reveal front sweeps")
    func revealOffsets() {
        let blocks = MarkdownParser.parse("alpha\n\nbeta\n\n- gamma")
        let flat = Array(MarkdownParser.plainText(of: blocks))
        var seen: [(String, Int)] = []
        func note(_ inline: MarkdownInline) { seen.append((plain(inline), inline.base)) }
        for block in blocks {
            switch block {
            case .paragraph(let t): note(t)
            case .list(_, _, let items):
                for item in items { for case .paragraph(let t) in item { note(t) } }
            default: break
            }
        }
        #expect(seen.map(\.0) == ["alpha", "beta", "gamma"])
        for (text, base) in seen {
            #expect(String(flat[base..<(base + text.count)]) == text)
        }
    }
}

@Suite("An unfinished tail is held back while a reply streams")
struct PartialBlockTrimmerTests {
    @Test("Half a table header waits for its divider")
    func headerWithoutDivider() {
        #expect(ChatText.trimmed(PartialBlockTrimmer.trim("Intro\n\n| a | b |")) == "Intro")
        #expect(ChatText.trimmed(PartialBlockTrimmer.trim("Intro\n\n| a | b |\n|---|--")) == "Intro")
    }

    @Test("A whole header and divider are shown")
    func headerWithDivider() {
        let text = "Intro\n\n| a | b |\n|---|---|"
        #expect(PartialBlockTrimmer.trim(text) == text)
    }

    @Test("A row still being typed waits for its closing bar")
    func unfinishedRow() {
        let text = "| a | b |\n|---|---|\n| 1 | 2 |\n| 3 | 4"
        #expect(PartialBlockTrimmer.trim(text) == "| a | b |\n|---|---|\n| 1 | 2 |")
    }

    @Test("A marker with nothing after it waits", arguments: ["Intro\n-", "Intro\n1.", "Intro\n##", "Intro\n>"])
    func bareMarker(_ text: String) {
        #expect(PartialBlockTrimmer.trim(text) == "Intro")
    }

    @Test("Inside an open code block nothing is held back")
    func insideCode() {
        let text = "Run:\n\n```sh\ncat file\n| grep x"
        #expect(PartialBlockTrimmer.trim(text) == text)
    }

    @Test("Ordinary prose and finished lines pass untouched")
    func prose() {
        #expect(PartialBlockTrimmer.trim("Just some words") == "Just some words")
        #expect(PartialBlockTrimmer.trim("- one\n- two\n") == "- one\n- two\n")
    }
}

@Suite("Bubble geometry shared by every message")
struct BubbleMetricsTests {
    @Test("A bubble takes at most 85% of the row, and never more than 540 points")
    func widths() {
        #expect(BubbleMetrics.width(in: 390) == 331)
        #expect(BubbleMetrics.width(in: 320) == 272)
        #expect(BubbleMetrics.width(in: 1024) == 540)
    }

    @Test("The numbers are the reference design's bubble style")
    func referenceNumbers() {
        #expect(BubbleMetrics.horizontalPadding == 16)
        #expect(BubbleMetrics.verticalPadding == 12)
        #expect(BubbleMetrics.minHeight == 44)
        #expect(BubbleMetrics.minWidth == 68)
    }
}


// MARK: - What the host stored is not always what he said

@MainActor
@Suite("Rows the host wrote for itself are read the way the host's own client reads them")
struct HostRowTests {
    private let skillBody = "# Work\nDo the thing.\n\n[Skill directory: /h/skills/work]\n"
        + "Resolve any relative paths against it, then run them with the terminal tool using the absolute path."

    private func single(_ name: String = "work", instruction: String? = nil, runtime: String? = nil) -> String {
        var text = "[IMPORTANT: The user has invoked the \"\(name)\" skill, indicating they want you to follow its instructions. "
            + "The full skill content is loaded below.]\n\n\(skillBody)"
        if let instruction { text += "\n\nThe user has provided the following instruction alongside the skill invocation: \(instruction)" }
        if let runtime { text += "\n\n[Runtime note: \(runtime)]" }
        return text
    }

    private func user(_ text: String, kind: String? = nil, metadata: Any? = nil) -> [String: Any] {
        var row: [String: Any] = ["role": "user", "content": text]
        if let kind { row["display_kind"] = kind }
        if let metadata { row["display_metadata"] = metadata }
        return row
    }

    private func assistant(_ text: String, kind: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["role": "assistant", "content": text]
        if let kind { row["display_kind"] = kind }
        return row
    }

    private let notProcessed = "Your request was not processed. Send it again if you still want me to carry it out."
    private let partial = "This turn did not complete. Some actions may already have run; verify their effects before resending."

    // MARK: skills

    @Test("A /skill turn shows what he typed, not the skill's body")
    func skillInvocation() {
        #expect(SkillScaffold.invocation(in: single()) == "/work")
        #expect(SkillScaffold.invocation(in: single(instruction: "fix the\nleak  now")) == "/work fix the leak now")
        #expect(SkillScaffold.invocation(in: single(instruction: "fix the leak", runtime: "cron")) == "/work fix the leak")
        #expect(SkillScaffold.invocation(in: single("/work", instruction: "go")) == "/work go")
    }

    @Test("A stacked invocation shows the keys he typed")
    func bundleInvocation() {
        let text = "[IMPORTANT: The user has invoked the \"/clean /work\" stacked skill bundle, loading 2 skills together. "
            + "Treat every skill below as active guidance for this turn.]\n\nSkills loaded: clean, work\n\n"
            + "User instruction: fix the leak\n\n[Loaded as part of the stacked skill invocation \"clean\".]\n# Clean"
        #expect(SkillScaffold.invocation(in: text) == "/clean /work fix the leak")
    }

    @Test("An auto-loaded skill shows the words that followed it")
    func autoLoaded() {
        let header = "[IMPORTANT: The \"work\" skill is auto-loaded. Follow its instructions for this session.]\n\n"
        #expect(SkillScaffold.invocation(in: header + skillBody + "\n\nPlease fix   the leak") == "Please fix the leak")
        #expect(SkillScaffold.invocation(in: header + skillBody) == "/work")
        let blocks = "\n\n[Skill config (work):\nkey: value\n]\n\n[Skill setup note: set it up]\n\n"
        #expect(SkillScaffold.invocation(in: header + skillBody + blocks + "Then this") == "Then this")
    }

    @Test("Ordinary words that only start like a header are left alone")
    func proseIsNotScaffold() {
        for prose in ["[IMPORTANT: The \"config\" file is broken]", "[IMPORTANT: The user has invoked the \"work",
                      "[IMPORTANT: The user has invoked the work skill", "Hello", ""] {
            #expect(SkillScaffold.invocation(in: prose) == nil)
            #expect(HostRow.hisWords(prose) == prose.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    @Test("An explicitly empty display projection never falls back to private content")
    func emptyDisplayProjection() {
        let row: [String: Any] = ["role": "user", "display_content": "", "content": "private model-facing instructions"]
        #expect(HermesChat.chatMessage(from: row) == nil)
    }

    @Test("A stored skill turn comes back as the invocation, in history")
    func skillInHistory() {
        let rows = [user(single(instruction: "fix the leak")), assistant("Done.")]
        #expect(HermesChat.transcript(from: rows).map(\.text) == ["/work fix the leak", "Done."])
    }

    // MARK: rows that are never painted

    @Test("Hidden rows, the model's merged copies and old heartbeat wakes are never painted")
    func hiddenRows() {
        let wake = "[Background process proc_1 heartbeat #7 — still running after 7m2s]"
        let rows: [[String: Any]] = [
            user("scaffold", kind: "hidden"),
            user("merged", metadata: ["model_only": true]),
            user("merged as text", metadata: "{\"model_only\": true}"),
            user(wake),
            user("Hi")]
        #expect(HermesChat.transcript(from: rows).map(\.text) == ["Hi"])
    }

    @Test("A user row is his only when the host has no other kind for it")
    func whoseWords() {
        let rows: [[String: Any]] = [
            user("model switch", kind: "model_switch"),
            user("a kind from a newer host", kind: "something_new"),
            user("auto continue", kind: "auto_continue"),
            user("/work go", kind: "skill_invocation"),
            user("stop that", kind: "steer"),
            user("plain")]
        #expect(HermesChat.transcript(from: rows).map(\.text) == ["/work go", "stop that", "plain"])
    }

    @Test("The routing note and warnings the host adds are not his words")
    func wrappings() {
        let note = "[Triggering message id: `1550380365858865156` — use as `message_id` for reply/react/pin via the discord tools.]"
        #expect(HostRow.hisWords("\(note)\n\nHello there") == "Hello there")
        #expect(HostRow.hisWords("Hello\n\n--- Context Warnings ---\n- @ context injection warning: too big") == "Hello")
    }

    // MARK: failed turns

    @Test("A failed turn is a quiet line, and it offers Retry for the prompt it closed")
    func failedTurnRetry() {
        let rows = [user("Fix the sign"), assistant(notProcessed, kind: "failed_turn")]
        let out = HermesChat.transcript(from: rows)
        #expect(out.count == 2)
        #expect(out[1].notice?.kind == .failedTurn)
        #expect(out[1].notice?.retry == "Fix the sign")
        #expect(ChatNotice.headline(out[1].text, offeringRetry: true) == "Your request was not processed.")
        #expect(ChatNotice.headline(out[1].text, offeringRetry: false) == notProcessed)
    }

    @Test("No Retry where sending the prompt again could repeat work")
    func noRetryAfterPartialWork() {
        let rows = [user("Fix the sign"), assistant(partial, kind: "failed_turn")]
        let out = HermesChat.transcript(from: rows)
        #expect(out[1].notice?.kind == .failedTurn)
        #expect(out[1].notice?.retry == nil)
        #expect(ChatNotice.headline(out[1].text, offeringRetry: false) == partial)
    }

    @Test("Retry needs a clean activity record and no tool event")
    func retryNeedsCleanRecord() {
        #expect(ChatNotice.retrySafety(sawToolEvent: false, hasActivityRecord: true, hasNonNoteStep: false) == .safe)
        #expect(ChatNotice.retrySafety(sawToolEvent: true, hasActivityRecord: true, hasNonNoteStep: false) == .unsafe)
        #expect(ChatNotice.retrySafety(sawToolEvent: false, hasActivityRecord: false, hasNonNoteStep: false) == .unsafe)
        #expect(ChatNotice.retrySafety(sawToolEvent: false, hasActivityRecord: true, hasNonNoteStep: true) == .unsafe)
    }

    @Test("A failure that an answer followed belongs to an older turn and offers nothing")
    func answeredFailure() {
        let rows = [user("Fix it"), assistant("Done."), assistant(notProcessed, kind: "failed_turn")]
        #expect(HermesChat.transcript(from: rows)[2].notice?.retry == nil)
    }

    @Test("A stored failure with no kind is still recognised by the host's own sentence")
    func legacyFailure() {
        let out = HermesChat.transcript(from: [user("Hi"), assistant(notProcessed)])
        #expect(out[1].notice?.kind == .failedTurn)
        #expect(HermesChat.transcript(from: [user("Hi"), assistant("Your request was not processed, so I wrote this instead.")])[1].notice == nil)
    }

    @Test("A picture cannot be sent again from a note, so a prompt with one offers no Retry")
    func retryNeedsEverythingBack() {
        var picture = ChatMessage(isUser: true, text: "Look")
        picture.attachments = [MessageAttachment(kind: .image, name: "a.png", path: "/h/a.png", content: nil, tokens: nil, isPaste: false)]
        #expect(HostRow.retryText(for: picture) == nil)
        var file = ChatMessage(isUser: true, text: "Read this")
        file.attachments = [MessageAttachment(kind: .file, name: "my plan.md", path: "/h/my plan.md", content: nil, tokens: nil, isPaste: false)]
        #expect(HostRow.retryText(for: file) == "@file:`/h/my plan.md`\n\nRead this")
        #expect(HostRow.retryText(for: ChatMessage(isUser: true, text: "")) == nil)
    }

    // MARK: a refused message

    @Test("A message the provider refused stays, with the host's line under it")
    func refusal() {
        let refused = user("Something", kind: "content_refused",
                           metadata: ["content_refused": ["notice": "That message was refused."]])
        let out = HermesChat.transcript(from: [refused])
        #expect(out.map(\.text) == ["Something", "That message was refused."])
        #expect(out[0].isUser && out[1].notice?.kind == .refused)
    }

    // MARK: live and stored agree

    @Test("A failure shown live and the same failure stored are one line")
    func liveAndStoredAreOne() {
        var live = ChatMessage(isUser: false, text: "The provider said no")
        live.notice = ChatNotice(kind: .failedTurn, retry: nil)
        let prompt = ChatMessage(isUser: true, text: "Fix it")
        var stored = ChatMessage(isUser: false, text: notProcessed)
        stored.notice = ChatNotice(kind: .failedTurn, retry: "Fix it")
        stored.serverID = "9"
        let merged = ConversationMerge.merge(current: [prompt, live], incoming: [prompt, stored], streamingID: nil)
        #expect(merged.count == 2)
        #expect(merged[1].notice?.retry == "Fix it")
        #expect(merged[1].text == notProcessed)
    }

    @Test("A failure is not folded into a reply with the same words")
    func noticeIsNotAReply() {
        let reply = ChatMessage(isUser: false, text: notProcessed)
        var stored = ChatMessage(isUser: false, text: notProcessed)
        stored.notice = ChatNotice(kind: .failedTurn, retry: nil)
        stored.serverID = "9"
        let merged = ConversationMerge.merge(current: [reply], incoming: [stored], streamingID: nil)
        #expect(merged.contains { $0.notice != nil })
    }

    @Test("A notice survives the cache")
    func noticeSurvivesCache() throws {
        var line = ChatMessage(isUser: false, text: notProcessed)
        line.notice = ChatNotice(kind: .failedTurn, retry: "Fix it")
        let back = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(line))
        #expect(back.notice == line.notice)
        #expect(back.text == notProcessed)
    }

    @Test("The cause rides under the line, in one run of words, and is not repeated")
    func detail() {
        let raw = "HTTP 429:\n  Rate limit   reached for the model"
        let rows = [user("Hi"), ["role": "assistant", "content": notProcessed, "display_kind": "failed_turn",
                                 "display_metadata": ["error": raw]] as [String: Any]]
        #expect(HermesChat.transcript(from: rows)[1].notice?.detail == "HTTP 429: Rate limit reached for the model")
        // as stored JSON text, the form an older host sends
        let text = "{\"error\": \"upstream timeout\"}"
        let older = [user("Hi"), ["role": "assistant", "content": notProcessed, "display_kind": "failed_turn",
                                  "display_metadata": text] as [String: Any]]
        #expect(HermesChat.transcript(from: older)[1].notice?.detail == "upstream timeout")
        #expect(ChatNotice.cleanedDetail("Your request was not processed.", avoiding: notProcessed) == nil)
        #expect(ChatNotice.cleanedDetail("   ", avoiding: notProcessed) == nil)
        #expect(ChatNotice.cleanedDetail(String(repeating: "word ", count: 200), avoiding: notProcessed)!.count <= 401)
    }

    @Test("A live failure borrows the host's own boundary sentence")
    func boundaryCopy() {
        #expect(ChatNotice.boundaryCopy(workRan: false) == notProcessed)
        #expect(ChatNotice.boundaryCopy(workRan: true) == partial)
    }
}
