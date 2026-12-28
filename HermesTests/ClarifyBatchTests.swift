import Testing
import Foundation
@testable import Hermes

/// Batched and multi-select clarification. The host locks one answer at a
/// time, lets an earlier one be replaced until the last lock, and reads a
/// multi-select answer as a JSON array of labels (HermesCLI's own form).
@Suite("Clarification batches and multiple selection")
@MainActor
struct ClarifyBatchTests {

    private func questions() -> [[String: Any]] {
        [["qid": "q1", "question": "Which area?", "choices": ["Desk", "Ceiling"]],
         ["qid": "q2", "question": "Which colours?", "choices": ["Oak", "Felt", "Steel"], "multi_select": true]]
    }

    @discardableResult
    private func ask(_ h: ChatHarness, params: [String: Any]) -> ChatMessage {
        h.chat.handleServerRequest(["method": "clarify", "id": "env-c", "params": params])
        return h.messages.last!
    }

    @Test("The host's multi_select flag reaches the question; no choices means no multi-select")
    func flagIsRead() {
        let h = ChatHarness()
        let card = ask(h, params: ["questions": questions()])
        #expect(card.request?.questions[0].multiSelect == false)
        #expect(card.request?.questions[1].multiSelect == true)

        let bare = ask(h, params: ["questions": [["qid": "q", "question": "Say something", "multi_select": true]]])
        #expect(bare.request?.questions.first?.multiSelect == false)
    }

    @Test("Several checked labels go out as one JSON array of labels, and read back as words")
    func multiSelectWireForm() async {
        let h = ChatHarness()
        let card = ask(h, params: ["question": "Which colours?", "choices": ["Oak", "Felt", "Steel"],
                                   "multi_select": true])
        guard let request = card.request else {
            Issue.record("no request")
            return
        }
        h.chat.answer(request: request, messageID: card.id, selections: ["Felt", "Oak"])
        await h.settle()
        #expect(h.messages[0].request?.resolved == "Felt, Oak")
        // The labels, not a JSON array, are what the card and the history show.
        #expect(PendingRequest.describe(h.messages[0].request?.resolved ?? "") == "Answered: Felt, Oak")
    }

    @Test("The wire form keeps the labels intact, including punctuation and non-ASCII")
    func wireRoundTrip() {
        let labels = ["Oak, oiled", "Felt — grey", "Steel"]
        let wire = HermesChat.multiSelectWire(labels)
        #expect(HermesChat.multiSelectDisplay(wire) == labels.joined(separator: ", "))
        // A plain typed answer is not re-interpreted as an array.
        #expect(HermesChat.multiSelectDisplay("Just felt") == "Just felt")
    }

    @Test("A batch stays open until the host says no question remains")
    func batchStaysOpen() async {
        let h = ChatHarness()
        let card = ask(h, params: ["questions": questions()])
        h.gateway.reply = ["status": "ok", "remaining": ["q2"]]
        h.chat.answer(request: card.request!, messageID: card.id, choice: "Desk")
        await h.settle()
        #expect(h.messages[0].request?.resolved == nil)
        #expect(h.messages[0].text == "Which colours?")
        #expect(RequestCard.questionPosition(h.messages[0].request!) == "Question 2 of 2")
        #expect(h.gateway.calls.first?.method == "clarify.lock")
        #expect(h.gateway.calls.first?.params["question_id"] as? String == "q1")
        // Nothing is submitted to the agent yet: only one answer is locked.
        #expect(h.gateway.calls.contains { $0.method == "clarify.respond" } == false)
    }

    @Test("Back returns to the previous question and re-answering replaces it, never appends")
    func backReplaces() async {
        let h = ChatHarness()
        let card = ask(h, params: ["questions": questions()])
        h.gateway.reply = ["status": "ok", "remaining": ["q2"]]
        h.chat.answer(request: card.request!, messageID: card.id, choice: "Desk")
        await h.settle()
        #expect(h.messages[0].request?.answeredCount == 1)

        h.chat.previousQuestion(messageID: card.id)
        #expect(h.messages[0].request?.answeredCount == 0)
        #expect(h.messages[0].text == "Which area?")
        // The earlier answer is still there to change.
        #expect(RequestCard.existingAnswer(h.messages[0].request!) == "Desk")

        h.chat.answer(request: h.messages[0].request!, messageID: card.id, choice: "Ceiling")
        await h.settle()
        #expect(h.messages[0].request?.answers == ["Ceiling"])
        #expect(h.gateway.calls.map { $0.params["question_id"] as? String } == ["q1", "q1"])
    }

    @Test("The last lock settles with every answer, in question order, and no Back remains")
    func lastLockSettles() async {
        let h = ChatHarness()
        let card = ask(h, params: ["questions": questions()])
        h.gateway.reply = ["status": "ok", "remaining": ["q2"]]
        h.chat.answer(request: card.request!, messageID: card.id, choice: "Desk")
        await h.settle()
        h.gateway.reply = ["status": "ok", "remaining": []]
        h.chat.answer(request: h.messages[0].request!, messageID: card.id, selections: ["Oak", "Steel"])
        await h.settle()
        #expect(h.messages[0].request?.resolved == "Desk · Oak, Steel")
        #expect(h.gateway.calls.last?.params["answer"] as? String == HermesChat.multiSelectWire(["Oak", "Steel"]))
        #expect(RequestCard.questionPosition(h.messages[0].request!) == nil)
        // Settled is settled: going back cannot change a submitted answer.
        h.chat.previousQuestion(messageID: card.id)
        #expect(h.messages[0].request?.answeredCount == 1)
    }

    @Test("An expired wait is not reported as an answered question")
    func expiredIsNotAnswered() async {
        let h = ChatHarness()
        let card = ask(h, params: ["questions": questions()])
        h.gateway.reply = ["status": "expired"]
        h.chat.answer(request: card.request!, messageID: card.id, choice: "Desk")
        await h.settle()
        #expect(h.messages[0].request?.resolved == "Expired")
        #expect(PendingRequest.describe("Expired") == "No longer needed")
    }

    @Test("A card saved before multi-select existed still decodes, as single answer")
    func cachedQuestionDecodes() throws {
        let old = #"{"id":"q1","text":"Which?","choices":["A","B"]}"#
        let question = try JSONDecoder().decode(PendingRequest.Question.self, from: Data(old.utf8))
        #expect(question.choices == ["A", "B"])
        #expect(question.multiSelect == false)
        #expect(RequestCard.checkedLabels("Oak, Steel", in: ["Oak", "Felt", "Steel"]) == ["Oak", "Steel"])
        #expect(RequestCard.checkedLabels(nil, in: ["Oak"]) == [])
    }
}
