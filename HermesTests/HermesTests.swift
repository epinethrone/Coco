import Testing
import Foundation
import SwiftUI
import AVFoundation
import Network
import Speech
@testable import Hermes

@Suite("Approval decision routing")
struct ApprovalRoutingTests {
    private func request(choices: [String], generation: Int? = nil) -> PendingRequest {
        PendingRequest(kind: .approval, envelopeID: "env-1", requestID: "req-1",
                       command: "rm -rf build", choices: choices, generation: generation)
    }

    @Test("Each offered choice keeps its own label")
    func labelsMatchChoices() {
        #expect(PendingRequest.approvalLabel("once") == "Allow once")
        #expect(PendingRequest.approvalLabel("session") == "Allow for session")
        #expect(PendingRequest.approvalLabel("always") == "Always allow")
        #expect(PendingRequest.approvalLabel("deny") == "Deny")
    }

    @Test("Only deny reads as a denial", arguments: ["once", "session", "always"])
    func allowNeverReadsAsDeny(choice: String) {
        #expect(PendingRequest.describe(choice) != "Denied")
        #expect(PendingRequest.describe("deny") == "Denied")
    }

    @Test("The chosen value is sent unchanged (legacy)", arguments: ["once", "session", "always", "deny"])
    func legacyCallCarriesChoice(choice: String) {
        let call = HermesChat.approvalRespondCall(request: request(choices: [choice, "deny"]), choice: choice,
                                                  runtimeID: "rt", profile: "default", canonical: false)
        #expect(call.method == "approval.respond")
        #expect(call.params["choice"] as? String == choice)
        #expect(call.params["request_id"] as? String == "req-1")
        #expect(call.params["prompt_id"] == nil)
    }

    @Test("The chosen value is sent unchanged (canonical)", arguments: ["once", "session", "always", "deny"])
    func canonicalCallCarriesChoice(choice: String) {
        let call = HermesChat.approvalRespondCall(request: request(choices: [choice, "deny"], generation: 7),
                                                  choice: choice, runtimeID: "rt", profile: "work", canonical: true)
        #expect(call.params["choice"] as? String == choice)
        #expect(call.params["prompt_id"] as? String == "req-1")
        #expect(call.params["execution_generation"] as? Int == 7)
        #expect(call.params["profile"] as? String == "work")
    }

    @Test("A canonical request without a generation falls back to the legacy call")
    func canonicalWithoutGeneration() {
        let call = HermesChat.approvalRespondCall(request: request(choices: ["once", "deny"]), choice: "once",
                                                  runtimeID: "rt", profile: "default", canonical: true)
        #expect(call.params["request_id"] as? String == "req-1")
        #expect(call.params["execution_generation"] == nil)
    }

    @Test("The host's list is used as given, with deny always present")
    func hostChoicesWin() {
        #expect(HermesChat.approvalChoices(params: ["choices": ["once"]]) == ["once", "deny"])
        #expect(HermesChat.approvalChoices(params: ["choices": ["once", "always", "deny"]]) == ["once", "always", "deny"])
    }

    @Test("Fallback choices follow the host's rules")
    func fallbackChoices() {
        #expect(HermesChat.approvalChoices(params: [:]) == ["once", "session", "always", "deny"])
        #expect(HermesChat.approvalChoices(params: ["smart_denied": true]) == ["once", "deny"])
        #expect(HermesChat.approvalChoices(params: ["kind": "network"]) == ["once", "always", "deny"])
        #expect(HermesChat.approvalChoices(params: ["allow_session": false]) == ["once", "deny"])
    }

    @Test("A reply that unblocked nothing is detectable")
    func resolvedCount() {
        #expect(HermesChat.approvalResolvedCount(in: ["resolved": 0]) == 0)
        #expect(HermesChat.approvalResolvedCount(in: ["resolved": 1]) == 1)
        #expect(HermesChat.approvalResolvedCount(in: [:]) == nil)
    }
}

@Suite("Activity outcome presentation")
struct ActivityOutcomeTests {
    private func entry(complete: Bool, outcome: String?) -> ProfileActivity {
        var item = ProfileActivity(title: "Task", summary: "")
        item.complete = complete
        item.outcome = outcome
        return item
    }

    @Test("Failed and stopped work never reads as Complete",
          arguments: ["Failed", "Stopped", "Denied", "Interrupted"])
    func notComplete(outcome: String) {
        let item = entry(complete: true, outcome: outcome)
        #expect(item.detailStatusText == outcome)
    }

    @Test("Failed, stopped and denied are red", arguments: ["Failed", "Stopped", "Denied"])
    func negativeIsRed(outcome: String) {
        #expect(entry(complete: true, outcome: outcome).detailStatusColor == .red)
    }

    @Test("Interrupted is not green")
    func interruptedNotGreen() {
        #expect(entry(complete: true, outcome: "Interrupted").detailStatusColor != .green)
    }

    @Test("Plain completion is green")
    func plainComplete() {
        let item = entry(complete: true, outcome: nil)
        #expect(item.detailStatusText == "Complete")
        #expect(item.detailStatusColor == .green)
    }

    @Test("Open work is in progress")
    func openWork() {
        let item = entry(complete: false, outcome: nil)
        #expect(item.detailStatusText == "In progress")
        #expect(item.detailStatusColor == .orange)
    }
}

// MARK: - Through the real handlers, with a stand-in host

@MainActor
final class FakeGateway: HermesGateway {
    var calls: [(method: String, params: [String: Any])] = []
    var reply: [String: Any] = ["resolved": 1]
    var failure: Error?
    /// While set, a call waits here until `release()`.
    var holding = false
    private var waiting: CheckedContinuation<Void, Never>?

    var isHeld: Bool { waiting != nil }

    override func call(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 30) async throws -> [String: Any] {
        calls.append((method, params))
        if holding { await withCheckedContinuation { waiting = $0 } }
        if let failure { throw failure }
        return reply
    }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}

@MainActor
final class ChatHarness {
    let gateway = FakeGateway()
    let chat: HermesChat
    let presence = PresenceStore()
    let connection: HermesConnection
    var messages: [ChatMessage] = []

    init(cache: ConversationCache = .shared, connection: HermesConnection? = nil) {
        self.connection = connection ?? HermesConnection(loadSavedServer: false)
        chat = HermesChat(gateway: gateway, cache: cache)
        presence.activities.removeAll()
        chat.configure(connection: self.connection, presence: presence,
                       append: { [unowned self] in messages.append($0) },
                       update: { [unowned self] id, change in
                           if let index = messages.firstIndex(where: { $0.id == id }) { change(&messages[index]) }
                       },
                       replaceAll: { [unowned self] in messages = $0 },
                       remove: { [unowned self] id in messages.removeAll { $0.id == id } },
                       provide: { [unowned self] in messages })
        chat.runtimeID = "rt"
    }

    deinit { MainActor.assumeIsolated { presence.activities.removeAll() } }

    func ask(envelope: String = "env-1", request: String = "req-1", choices: [String] = ["once", "deny"]) -> ChatMessage {
        chat.handleServerRequest(["method": "approval", "id": envelope,
                                  "params": ["request_id": request, "command": "ls", "choices": choices]])
        return messages.last!
    }

    func canonicalApproval(generation: Int = 7) -> ChatMessage {
        gateway.canonical = true
        chat.handleServerRequest(["method": "approval", "id": "prompt",
                                  "params": ["request_id": "prompt", "session_id": "rt",
                                             "execution_generation": generation, "choices": ["once", "deny"]]])
        return messages.last!
    }

    func broadcastSettled(generation: Int = 7) {
        chat.handleEvent(["type": "approval.settled", "session_id": "rt",
                          "payload": ["prompt_id": "prompt", "execution_generation": generation]])
    }

    func cancel(ids: [String], session: String = "rt") {
        chat.handleEvent(["type": "approval.cancelled",
                          "payload": ["session_id": session, "stored_session_id": "stored", "reason": "interrupt",
                                      "cancelled_count": ids.count, "request_ids": ids]])
    }

    func settle() async { for _ in 0..<5 { await Task.yield() } }
}

@Suite("Approvals through the chat handlers")
@MainActor
struct ApprovalHandlerTests {
    @Test("A host approval becomes one open card and one open history entry")
    func cardAppears() {
        let h = ChatHarness()
        let card = h.ask()
        #expect(card.request?.choices == ["once", "deny"])
        #expect(card.request?.resolved == nil)
        #expect(h.presence.requestEntry(envelope: "env-1")?.complete == false)
    }

    @Test("A replayed approval does not add a second card")
    func replayKeepsOneCard() {
        let h = ChatHarness()
        _ = h.ask()
        _ = h.ask()
        #expect(h.messages.count == 1)
    }

    @Test("Allow sends allow and settles as allowed", arguments: [("once", "Allowed once"), ("session", "Allowed for the session"), ("always", "Always allowed")])
    func allowRoutes(choice: String, outcome: String) async {
        let h = ChatHarness()
        let card = h.ask(choices: ["once", "session", "always", "deny"])
        await h.chat.answerAndWait(messageID: card.id, choice: choice)
        #expect(h.gateway.calls.count == 1)
        #expect(h.gateway.calls.first?.params["choice"] as? String == choice)
        #expect(h.messages.first?.request?.resolved == choice)
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == outcome)
    }

    @Test("Deny sends deny and is the only path that reads as Denied")
    func denyRoutes() async {
        let h = ChatHarness()
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "deny")
        #expect(h.gateway.calls.first?.params["choice"] as? String == "deny")
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "Denied")
    }

    @Test("A reply that unblocked nothing settles as no longer needed, not as a decision")
    func nothingUnblocked() async {
        let h = ChatHarness()
        h.gateway.reply = ["resolved": 0]
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.resolved == "Expired")
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "No longer needed")
    }

    @Test("A second tap while the first is in flight sends nothing more")
    func duplicateInFlight() async {
        let h = ChatHarness()
        h.gateway.holding = true
        let card = h.ask()
        let first = Task { await h.chat.answerAndWait(messageID: card.id, choice: "once") }
        await h.settle()
        #expect(h.gateway.isHeld)
        await h.chat.answerAndWait(messageID: card.id, choice: "deny")
        #expect(h.gateway.calls.count == 1)
        h.gateway.release()
        await first.value
        #expect(h.messages.first?.request?.resolved == "once")
    }

    @Test("The card reads as sending while an answer is in flight, and not before or after")
    func sendingWhileInFlight() async {
        let h = ChatHarness()
        h.gateway.holding = true
        let card = h.ask()
        #expect(!h.chat.answeringMessages.contains(card.id))
        let first = Task { await h.chat.answerAndWait(messageID: card.id, choice: "once") }
        await h.settle()
        #expect(h.chat.answeringMessages.contains(card.id))
        h.gateway.release()
        await first.value
        #expect(!h.chat.answeringMessages.contains(card.id))
    }

    @Test("A refused send stops reading as sending and leaves the card answerable")
    func sendingEndsOnFailure() async {
        let h = ChatHarness()
        h.gateway.failure = HermesRPCError(code: -1, message: "down")
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(!h.chat.answeringMessages.contains(card.id))
        #expect(h.messages.first?.request?.resolved == nil)
    }

    @Test("Sending state belongs to one card only")
    func sendingIsPerCard() async {
        let h = ChatHarness()
        h.gateway.holding = true
        let one = h.ask(envelope: "env-1", request: "req-1")
        let two = h.ask(envelope: "env-2", request: "req-2")
        let first = Task { await h.chat.answerAndWait(messageID: one.id, choice: "once") }
        await h.settle()
        #expect(h.chat.answeringMessages == [one.id])
        #expect(!h.chat.answeringMessages.contains(two.id))
        h.gateway.release()
        await first.value
    }

    @Test("The pending projection changes immediately with chat and profile answers")
    func sharedPendingProjection() async throws {
        let h = ChatHarness()
        let one = h.ask()
        let two = h.ask(envelope: "env-2", request: "req-2")
        #expect(h.presence.openRequests.map(\.messageID) == [one.id, two.id])
        let first = try #require(one.request)
        h.chat.answer(request: first, messageID: one.id, choice: "once")
        await h.settle()
        #expect(h.presence.openRequests.map(\.messageID) == [two.id])
        let profileCopy = try #require(h.presence.openRequests.first)
        h.chat.answer(request: profileCopy.request, messageID: profileCopy.messageID, choice: "deny")
        await h.settle()
        #expect(h.presence.openRequests.isEmpty)
        #expect(h.messages.map { $0.request?.resolved } == ["once", "deny"])
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "Allowed once")
        #expect(h.presence.requestEntry(envelope: "env-2")?.outcome == "Denied")
    }

    @Test("An outdated surface cannot re-register a settled or missing card")
    func staleSurfaceTap() async throws {
        let h = ChatHarness()
        let card = h.ask()
        let request = try #require(card.request)
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        h.chat.answer(request: request, messageID: card.id, choice: "deny")
        h.chat.answer(request: request, messageID: UUID(), choice: "deny")
        await h.settle()
        h.cancel(ids: ["req-1"])
        #expect(h.gateway.calls.count == 1)
        #expect(h.presence.openRequests.isEmpty)
        #expect(h.messages.first?.request?.resolved == "once")
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "Allowed once")
    }

    @Test("A failed response is reflected on both surfaces and can be retried")
    func sharedFailure() async throws {
        let h = ChatHarness()
        let card = h.ask()
        h.gateway.failure = HermesRPCError(code: -1, message: "offline")
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.presence.openRequests.first?.request.sendFailed == true)
        #expect(h.presence.openRequests.first?.request == h.messages.first?.request)
        h.gateway.failure = nil
        let open = try #require(h.presence.openRequests.first)
        h.chat.answer(request: open.request, messageID: open.messageID, choice: "deny")
        await h.settle()
        #expect(h.presence.openRequests.isEmpty)
        #expect(h.messages.first?.request?.resolved == "deny")
    }

    @Test("Canonical settlement arriving before acknowledgement cannot overwrite the user's decision")
    func settlementBeforeReply() async {
        let h = ChatHarness()
        let card = h.canonicalApproval()
        h.gateway.holding = true
        h.gateway.reply = ["status": "resolved", "prompt_id": "prompt"]
        let first = Task { await h.chat.answerAndWait(messageID: card.id, choice: "once") }
        await h.settle()
        h.broadcastSettled()
        #expect(h.presence.openRequests.map(\.messageID) == [card.id])
        h.gateway.release()
        await first.value
        #expect(h.presence.openRequests.isEmpty)
        #expect(h.messages.first?.request?.resolved == "once")
        #expect(h.presence.requestEntry(envelope: "prompt")?.outcome == "Allowed once")
        h.broadcastSettled()
        #expect(h.presence.requestEntry(envelope: "prompt")?.outcome == "Allowed once")
    }

    @Test("Already-resolved canonical replies remain neutral")
    func alreadyResolved() async {
        let h = ChatHarness()
        let card = h.canonicalApproval()
        h.gateway.reply = ["status": "already_resolved", "prompt_id": "prompt"]
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.resolved == "Expired")
        #expect(h.presence.openRequests.isEmpty)
        #expect(h.presence.requestEntry(envelope: "prompt")?.outcome == "No longer needed")
    }

    @Test("A settlement event plus a lost response never claims a decision")
    func lostCanonicalReply() async {
        let h = ChatHarness()
        let card = h.canonicalApproval()
        h.gateway.holding = true
        h.gateway.failure = HermesRPCError(code: -1, message: "timeout")
        let first = Task { await h.chat.answerAndWait(messageID: card.id, choice: "deny") }
        await h.settle()
        h.broadcastSettled()
        h.gateway.release()
        await first.value
        #expect(h.messages.first?.request?.resolved == "Expired")
        #expect(h.presence.openRequests.isEmpty)
        #expect(h.presence.requestEntry(envelope: "prompt")?.outcome == "No longer needed")
    }

    @Test("Malformed or mismatched approval receipts do not assert success")
    func unconfirmedCanonicalReply() async {
        let h = ChatHarness()
        let card = h.canonicalApproval()
        h.gateway.reply = ["status": "resolved", "prompt_id": "different"]
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.resolved == nil)
        #expect(h.presence.openRequests.first?.request.sendFailed == true)
        h.broadcastSettled(generation: 6)
        #expect(h.presence.openRequests.count == 1)
        h.broadcastSettled()
        #expect(h.messages.first?.request?.resolved == "Expired")
        #expect(h.presence.openRequests.isEmpty)
    }

    @Test("An open request replay repairs provisional history after relaunch")
    func replayRepairsProvisionalHistory() async {
        let h = ChatHarness()
        let card = h.ask()
        h.presence.activities = PresenceStore.settledAfterRelaunch(h.presence.activities)
        #expect(h.presence.requestEntry(envelope: "env-1")?.requestAwaitingReconciliation == true)
        _ = h.ask()
        #expect(h.messages.count == 1)
        #expect(h.presence.requestEntry(envelope: "env-1")?.complete == false)
        await h.chat.answerAndWait(messageID: card.id, choice: "deny")
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "Denied")
        #expect(h.presence.openRequests.isEmpty)
    }

    // MARK: Reconnect and relaunch

    @Test("A request the host still holds stays open on its own card, with no duplicate")
    func reconnectKeepsHostHeldRequest() {
        let h = ChatHarness()
        let card = h.ask(envelope: "env-1", request: "req-1")
        let carried = h.messages.map(\.id)
        h.chat.beginReplayCollection()
        h.chat.adoptOpenRequests(from: ["open_requests": [
            ["id": "env-1", "method": "approval", "params": ["request_id": "req-1", "command": "ls"]],
        ]])
        h.chat.reconcileCarriedRequests(carried)
        #expect(h.messages.count == 1)
        #expect(h.messages.first?.id == card.id)
        #expect(h.messages.first?.request?.resolved == nil)
        #expect(h.presence.requestEntry(envelope: "env-1")?.complete == false)
    }

    @Test("A card the host no longer lists is settled as no longer needed, never as allowed or denied")
    func reconnectSettlesRequestTheHostDropped() {
        let h = ChatHarness()
        _ = h.ask(envelope: "env-1", request: "req-1")
        let carried = h.messages.map(\.id)
        h.chat.beginReplayCollection()
        h.chat.adoptOpenRequests(from: ["session_id": "rt"])          // key left out: nothing open
        h.chat.reconcileCarriedRequests(carried)
        #expect(h.messages.first?.request?.resolved == "Expired")
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "No longer needed")
    }

    @Test("Only the dropped card settles when the host lists some of them")
    func reconnectSettlesOnlyTheDroppedOne() {
        let h = ChatHarness()
        _ = h.ask(envelope: "env-1", request: "req-1")
        _ = h.ask(envelope: "env-2", request: "req-2")
        let carried = h.messages.map(\.id)
        h.chat.beginReplayCollection()
        h.chat.adoptOpenRequests(from: ["open_requests": [
            ["id": "env-2", "method": "approval", "params": ["request_id": "req-2", "command": "ls"]],
        ]])
        h.chat.reconcileCarriedRequests(carried)
        #expect(h.messages.count == 2)
        #expect(h.messages[0].request?.resolved == "Expired")
        #expect(h.messages[1].request?.resolved == nil)
    }

    @Test("A card already answered is left as it was on reconnect")
    func reconnectLeavesAnsweredCardAlone() async {
        let h = ChatHarness()
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        let carried = h.messages.map(\.id)
        h.chat.beginReplayCollection()
        h.chat.reconcileCarriedRequests(carried)
        #expect(h.messages.first?.request?.resolved == "once")
    }

    @Test("A host restart loses its requests: the phone's cards settle, and a late answer cannot revive one")
    func reconnectAfterHostRestart() async {
        let h = ChatHarness()
        let card = h.ask()
        let carried = h.messages.map(\.id)
        h.chat.beginReplayCollection()
        h.chat.reconcileCarriedRequests(carried)
        #expect(h.messages.first?.request?.resolved == "Expired")
        let before = h.gateway.calls.count
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.gateway.calls.count == before)
        #expect(h.messages.first?.request?.resolved == "Expired")
    }

    @Test("Going offline settles nothing: an open card stays open until the host's own state says otherwise")
    func offlineLeavesCardsOpen() {
        let h = ChatHarness()
        let card = h.ask()
        h.gateway.onClose?("closed")
        #expect(h.messages.first?.id == card.id)
        #expect(h.messages.first?.request?.resolved == nil)
        #expect(h.presence.requestEntry(envelope: "env-1")?.complete == false)
    }

    @Test("A replay arriving after a card settled neither duplicates nor reopens it")
    func lateReplayDoesNotReviveCard() {
        let h = ChatHarness()
        _ = h.ask()
        let carried = h.messages.map(\.id)
        h.chat.beginReplayCollection()
        h.chat.reconcileCarriedRequests(carried)
        #expect(h.messages.first?.request?.resolved == "Expired")
        _ = h.ask()                                   // the same envelope arrives again
        #expect(h.messages.count == 1)
        #expect(h.messages.first?.request?.resolved == "Expired")
    }

    @Test("Several reconciliations in a row are harmless")
    func reconcileTwice() {
        let h = ChatHarness()
        _ = h.ask()
        let carried = h.messages.map(\.id)
        h.chat.beginReplayCollection()
        h.chat.reconcileCarriedRequests(carried)
        h.chat.beginReplayCollection()
        h.chat.reconcileCarriedRequests(carried)
        #expect(h.messages.count == 1)
        #expect(h.messages.first?.request?.resolved == "Expired")
    }

    @Test("A tap on an already settled card sends nothing")
    func duplicateAfterSettled() async {
        let h = ChatHarness()
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        await h.chat.answerAndWait(messageID: card.id, choice: "deny")
        #expect(h.gateway.calls.count == 1)
        #expect(h.messages.first?.request?.resolved == "once")
    }

    @Test("A host cancellation withdraws the matching open card and its history entry")
    func cancelWithdraws() {
        let h = ChatHarness()
        _ = h.ask()
        h.cancel(ids: ["req-1"])
        #expect(h.messages.first?.request?.resolved == "Withdrawn")
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "Withdrawn by Hermes")
    }

    @Test("A cancellation for another session or another request leaves the card open")
    func cancelScoped() {
        let h = ChatHarness()
        _ = h.ask()
        h.cancel(ids: ["req-1"], session: "someone-else")
        h.cancel(ids: ["req-other"])
        #expect(h.messages.first?.request?.resolved == nil)
    }

    @Test("A late answer never overwrites a withdrawn card")
    func staleAnswerAfterCancel() async {
        let h = ChatHarness()
        h.gateway.holding = true
        let card = h.ask()
        let answer = Task { await h.chat.answerAndWait(messageID: card.id, choice: "once") }
        await h.settle()
        h.cancel(ids: ["req-1"])
        h.gateway.release()
        await answer.value
        #expect(h.messages.first?.request?.resolved == "Withdrawn")
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "Withdrawn by Hermes")
    }

    @Test("A failed send leaves the card open and marked as unsent")
    func failedSend() async {
        let h = ChatHarness()
        h.gateway.failure = HermesRPCError(code: -1, message: "down")
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.resolved == nil)
        #expect(h.messages.first?.request?.sendFailed == true)
    }

    // MARK: Duplicate and uncertain decisions

    @Test("With no session to send through, nothing is sent and the card stays answerable")
    func disconnectedSendsNothing() async {
        let h = ChatHarness()
        h.chat.runtimeID = nil
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.gateway.calls.isEmpty)
        #expect(h.messages.first?.request?.resolved == nil)
        #expect(h.messages.first?.request?.sendFailed == true)
        #expect(!h.chat.answeringMessages.contains(card.id))
    }

    @Test("A host that says the request is gone settles the card as no longer needed",
          arguments: ["request not found", "No pending approval", "approval expired"])
    func hostRejectionSettles(message: String) async {
        let h = ChatHarness()
        h.gateway.failure = HermesRPCError(code: 4001, message: message)
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.resolved == "Expired")
        #expect(h.presence.requestEntry(envelope: "env-1")?.outcome == "No longer needed")
    }

    @Test("Any other host rejection leaves the card open, unsent, and never reads as a decision")
    func otherRejectionStaysOpen() async {
        let h = ChatHarness()
        h.gateway.failure = HermesRPCError(code: 5000, message: "internal error")
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.resolved == nil)
        #expect(h.messages.first?.request?.sendFailed == true)
        #expect(h.presence.requestEntry(envelope: "env-1")?.complete == false)
    }

    @Test("An answer whose reply was lost: the retry finds nothing waiting and settles as no longer needed")
    func lostReplyThenRetry() async {
        let h = ChatHarness()
        h.gateway.failure = HermesRPCError(code: -1, message: "timed out")
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.sendFailed == true)
        h.gateway.failure = nil
        h.gateway.reply = ["resolved": 0]
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.resolved == "Expired")
        #expect(h.messages.first?.request?.sendFailed == false)
    }

    @Test("Two different choices tapped together send one decision only")
    func twoChoicesOneDecision() async {
        let h = ChatHarness()
        h.gateway.holding = true
        let card = h.ask()
        h.chat.answer(messageID: card.id, choice: "once")
        await h.settle()
        h.chat.answer(messageID: card.id, choice: "deny")
        await h.settle()
        #expect(h.gateway.calls.count == 1)
        h.gateway.holding = false
        h.gateway.release()
        await h.settle()
        #expect(h.messages.first?.request?.resolved == "once")
        #expect(h.gateway.calls.count == 1)
    }

    @Test("A retry that succeeds clears the unsent mark")
    func retryClearsUnsent() async {
        let h = ChatHarness()
        h.gateway.failure = HermesRPCError(code: -1, message: "down")
        let card = h.ask()
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        h.gateway.failure = nil
        await h.chat.answerAndWait(messageID: card.id, choice: "once")
        #expect(h.messages.first?.request?.resolved == "once")
        #expect(h.messages.first?.request?.sendFailed == false)
    }
}

@Suite("Activity outcomes through reload and interruption")
@MainActor
struct ActivityReloadTests {
    private func step(_ state: ProfileStep.StepState) -> ProfileStep {
        ProfileStep(toolID: "t", title: "Step", detail: "", state: state, command: "tool")
    }

    private func entry(complete: Bool, outcome: String?, kind: ActivityKind = .task,
                       steps: [ProfileStep] = []) -> ProfileActivity {
        var item = ProfileActivity(kind: kind, title: "Task", summary: "")
        item.complete = complete
        item.outcome = outcome
        item.steps = steps
        return item
    }

    @Test("Work still open when the app ended reloads as Interrupted, not as Complete")
    func openWorkReloadsInterrupted() {
        let settled = PresenceStore.settledAfterRelaunch([entry(complete: false, outcome: nil, steps: [step(.current)])])
        #expect(settled[0].complete)
        #expect(settled[0].detailStatusText == "Interrupted")
        #expect(settled[0].detailStatusColor != .green)
        #expect(settled[0].steps[0].state == .pending)
    }

    @Test("An open request reloads as no longer needed")
    func openRequestReloads() {
        let settled = PresenceStore.settledAfterRelaunch([entry(complete: false, outcome: nil, kind: .approval)])
        #expect(settled[0].outcome == "No longer needed")
    }

    @Test("Recorded outcomes survive a reload unchanged", arguments: ["Failed", "Stopped", "Denied", "Connection dropped"])
    func recordedOutcomeKept(outcome: String) {
        let settled = PresenceStore.settledAfterRelaunch([entry(complete: true, outcome: outcome)])
        #expect(settled[0].outcome == outcome)
        #expect(settled[0].detailStatusColor != .green)
    }

    @Test("A plain completed entry stays complete after reload")
    func completedStaysComplete() {
        let settled = PresenceStore.settledAfterRelaunch([entry(complete: true, outcome: nil)])
        #expect(settled[0].detailStatusText == "Complete")
    }

    @Test("The outcome survives saving and loading")
    func outcomeRoundTrips() throws {
        let original = [entry(complete: true, outcome: "Failed", steps: [step(.failed)])]
        let decoded = try JSONDecoder().decode([ProfileActivity].self, from: JSONEncoder().encode(original))
        #expect(decoded[0].outcome == "Failed")
        #expect(decoded[0].steps[0].state == .failed)
    }

    @Test("A host error ends the run as Failed")
    func hostErrorFails() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "web_search", "tool_id": "a"]])
        h.chat.handleEvent(["type": "error", "payload": ["message": "boom"]])
        let item = h.presence.activities.first
        #expect(item?.complete == true)
        #expect(item?.outcome == "Failed")
        #expect(item?.detailStatusColor == .red)
    }

    @Test("Leaving mid-run ends the entry as Interrupted")
    func detachMidRunInterrupts() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "web_search", "tool_id": "a"]])
        h.chat.detach()
        let item = h.presence.activities.first
        #expect(item?.complete == true)
        #expect(item?.outcome == "Interrupted")
        #expect(item?.detailStatusColor != .green)
    }

    @Test("A tool the host never reported finished is not shown as done when the run ends")
    func unconfirmedToolNotDone() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "web_search", "tool_id": "a"]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "completed", "text": "Done."]])
        let item = h.presence.activities.first
        #expect(item?.complete == true)
        #expect(item?.steps.first?.state == .pending)
    }

    @Test("A confirmed tool shows done and a failed one shows failed")
    func confirmedToolStates() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "web_search", "tool_id": "a"]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "web_search", "tool_id": "a"]])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "read_file", "tool_id": "b"]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "read_file", "tool_id": "b", "error": "nope"]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "completed", "text": "Done."]])
        let steps = h.presence.activities.first?.steps ?? []
        #expect(steps.map(\.state) == [.done, .failed])
    }
}

@Suite("History from the host reads only what the host says")
@MainActor
struct TranscriptReloadTests {
    @Test("A plain assistant row keeps its text and its host id")
    func plainRow() {
        let m = HermesChat.chatMessage(from: ["role": "assistant", "content": "Hello", "messageId": "m1"])
        #expect(m?.text == "Hello")
        #expect(m?.serverID == "m1")
        #expect(m?.isUser == false)
    }

    @Test("Text parts join and tool parts never leak into the chat")
    func nestedParts() {
        let m = HermesChat.chatMessage(from: ["role": "assistant", "content": [
            ["type": "text", "text": "First"],
            ["type": "tool_use", "name": "rm", "input": ["path": "/"]],
            ["type": "text", "text": "Second"],
        ]])
        #expect(m?.text == "First\nSecond")
    }

    @Test("Typed reasoning and tool content cannot fall back to a model-only raw text field")
    func typedPrivateContent() {
        for content: Any in [["type": "reasoning", "text": "Private draft"], [["type": "reasoning", "text": "Private draft"]]] {
            #expect(HermesChat.chatMessage(from: ["role": "assistant", "content": content, "text": "Private draft"]) == nil)
        }
        let visible = HermesChat.chatMessage(from: ["role": "assistant", "content": ["type": "text", "text": "Answer"]])
        #expect(visible?.text == "Answer")
    }

    @Test("What the host displays wins over the model-facing text")
    func displayContentWins() {
        let m = HermesChat.chatMessage(from: ["role": "user", "content": "raw prompt", "display_content": "What the user typed"])
        #expect(m?.text == "What the user typed")
        #expect(m?.isUser == true)
    }

    @Test("Hidden, tool, system and empty rows are not shown")
    func skippedRows() {
        #expect(HermesChat.chatMessage(from: ["role": "assistant", "content": "x", "display_kind": "hidden"]) == nil)
        #expect(HermesChat.chatMessage(from: ["role": "tool", "content": "result"]) == nil)
        #expect(HermesChat.chatMessage(from: ["role": "system", "content": "rules"]) == nil)
        #expect(HermesChat.chatMessage(from: ["role": "assistant", "content": "   "]) == nil)
        #expect(HermesChat.chatMessage(from: ["role": "assistant", "content": [["type": "tool_use"]]]) == nil)
    }
}

@Suite("Tool completion and event order")
@MainActor
struct ToolCompletionTests {
    private func run(_ steps: (ChatHarness) -> Void) -> (ChatHarness, ProfileActivity?) {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        steps(h)
        return (h, h.presence.activities.first)
    }

    private func start(_ h: ChatHarness, _ id: String, _ name: String = "web_search") {
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": name, "tool_id": id]])
    }

    private func complete(_ h: ChatHarness, _ id: String, _ name: String = "web_search", result: Any? = nil, extra: [String: Any] = [:]) {
        var payload: [String: Any] = ["name": name, "tool_id": id]
        if let result { payload["result"] = result }
        payload.merge(extra) { $1 }
        h.chat.handleEvent(["type": "tool.complete", "payload": payload])
    }

    private func end(_ h: ChatHarness, status: String = "complete") {
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": status, "text": "Done."]])
    }

    @Test("The host's own wording for a finished turn is a plain success, not a failure")
    func hostCompleteWord() {
        let (_, item) = run { h in start(h, "a"); complete(h, "a"); end(h) }
        #expect(item?.complete == true)
        #expect(item?.outcome == nil)
        #expect(item?.detailStatusText == "Complete")
        #expect(item?.steps.first?.state == .done)
    }

    @Test("A terminal command that exited non-zero shows failed")
    func terminalExitCode() {
        let (_, item) = run { h in
            start(h, "a", "terminal")
            complete(h, "a", "terminal", result: ["exit_code": 1, "output": "boom"])
            end(h)
        }
        #expect(item?.steps.first?.state == .failed)
    }

    @Test("A terminal command that exited zero shows done")
    func terminalSuccess() {
        let (_, item) = run { h in
            start(h, "a", "terminal")
            complete(h, "a", "terminal", result: ["exit_code": 0])
            end(h)
        }
        #expect(item?.steps.first?.state == .done)
    }

    @Test("A result that says success is false, or carries an error, shows failed")
    func resultFailure() {
        let (_, item) = run { h in
            start(h, "a"); complete(h, "a", result: ["success": false, "error": "no network"])
            start(h, "b"); complete(h, "b", result: ["success": false])
            start(h, "c"); complete(h, "c", result: ["error": "bad request"])
            end(h)
        }
        #expect(item?.steps.map(\.state) == [.failed, .failed, .failed])
    }

    @Test("A denied or timed-out approval reported by the host shows failed")
    func userSummaryFailure() {
        let (_, item) = run { h in
            start(h, "a", "terminal")
            complete(h, "a", "terminal", result: ["user_summary": "You denied this command.", "exit_code": 0])
            end(h)
        }
        #expect(item?.steps.first?.state == .failed)
    }

    @Test("An error nested inside a successful result is data, not a failed call")
    func nestedErrorIsData() {
        let (_, item) = run { h in
            start(h, "a"); complete(h, "a", result: ["success": true, "page": ["error": "404 shown on the page"]])
            end(h)
        }
        #expect(item?.steps.first?.state == .done)
    }

    @Test("A late tool completion after the turn ended changes nothing that was already settled")
    func lateCompletionIsIgnored() {
        let (h, item) = run { h in start(h, "a"); end(h) }
        #expect(item?.steps.first?.state == .pending)
        complete(h, "a")
        let after = h.presence.activities.first
        #expect(after?.steps.first?.state == .pending)
        #expect(after?.complete == true)
    }

    @Test("When the turn is announced finished while the session still runs, a tool completion in between still counts")
    func completionBeforeSessionStops() {
        let (h, _) = run { h in
            h.chat.handleEvent(["type": "session.info", "payload": ["running": true]])
            start(h, "a"); end(h)
        }
        complete(h, "a")
        h.chat.handleEvent(["type": "session.info", "payload": ["running": false]])
        let item = h.presence.activities.first
        #expect(item?.steps.first?.state == .done)
        #expect(item?.complete == true)
    }

    @Test("An error ends the run as Failed and leaves an unreported tool unknown")
    func errorMidTool() {
        let (_, item) = run { h in
            start(h, "a")
            h.chat.handleEvent(["type": "error", "payload": ["message": "model unavailable"]])
        }
        #expect(item?.outcome == "Failed")
        #expect(item?.steps.first?.state == .pending)
        #expect(item?.detailStatusColor == .red)
    }

    @Test("An interrupted turn is Stopped, never Complete, and its open tool is unknown")
    func abortMidTool() {
        let (_, item) = run { h in start(h, "a"); end(h, status: "interrupted") }
        #expect(item?.outcome == "Stopped")
        #expect(item?.steps.first?.state == .pending)
        #expect(item?.detailStatusColor == .red)
    }

    @Test("A dropped connection mid-tool ends the entry as dropped, with the tool unknown")
    func reconnectMidTool() {
        let (h, _) = run { h in start(h, "a") }
        h.gateway.onClose?("closed")
        let item = h.presence.activities.first
        #expect(item?.complete == true)
        #expect(item?.outcome == "Connection dropped")
        #expect(item?.steps.first?.state == .pending)
        #expect(item?.detailStatusColor != .green)
    }

    @Test("Parallel tools settle each by its own id")
    func parallelTools() {
        let (_, item) = run { h in
            start(h, "a"); start(h, "b")
            complete(h, "b", result: ["success": false, "error": "x"])
            complete(h, "a")
            end(h)
        }
        #expect(item?.steps.map(\.state) == [.done, .failed])
    }
}

@Suite("Complete is qualified by its steps")
@MainActor
struct ActivityQualifierTests {
    private func entry(_ states: [ProfileStep.StepState], complete: Bool = true, outcome: String? = nil) -> ProfileActivity {
        var item = ProfileActivity(title: "Task", summary: "")
        item.complete = complete
        item.outcome = outcome
        item.steps = states.map { ProfileStep(toolID: nil, title: "s", detail: "", state: $0, command: nil) }
        return item
    }

    @Test("Every step done reads Complete, green")
    func allDone() {
        let item = entry([.done, .done])
        #expect(item.detailStatusText == "Complete")
        #expect(item.detailStatusColor == .green)
    }

    @Test("No steps at all reads Complete, green")
    func noSteps() {
        #expect(entry([]).detailStatusText == "Complete")
        #expect(entry([]).detailStatusColor == .green)
    }

    @Test("One failed step reads singular, amber")
    func oneFailed() {
        let item = entry([.done, .failed])
        #expect(item.detailStatusText == "Complete · 1 step failed")
        #expect(item.detailStatusColor == ProfileActivity.amber)
    }

    @Test("Several failed steps read plural")
    func manyFailed() {
        #expect(entry([.failed, .failed, .done]).detailStatusText == "Complete · 2 steps failed")
    }

    @Test("One unconfirmed step reads singular, amber")
    func oneUnconfirmed() {
        let item = entry([.done, .pending])
        #expect(item.detailStatusText == "Complete · 1 step unconfirmed")
        #expect(item.detailStatusColor == ProfileActivity.amber)
    }

    @Test("Several unconfirmed steps read plural")
    func manyUnconfirmed() {
        #expect(entry([.pending, .pending, .pending]).detailStatusText == "Complete · 3 steps unconfirmed")
    }

    @Test("Mixed failed and unconfirmed steps are both counted")
    func mixed() {
        let item = entry([.failed, .pending, .pending, .done])
        #expect(item.detailStatusText == "Complete · 1 step failed, 2 unconfirmed")
        #expect(item.detailStatusColor == ProfileActivity.amber)
    }

    @Test("Interrupted stays neutral whatever its steps")
    func interrupted() {
        let item = entry([.done, .pending], outcome: "Interrupted")
        #expect(item.detailStatusText == "Interrupted")
        #expect(item.detailStatusColor == .secondary)
    }

    @Test("A failed turn stays Failed, red, with its steps untouched")
    func failedTurn() {
        let item = entry([.done, .pending], outcome: "Failed")
        #expect(item.detailStatusText == "Failed")
        #expect(item.detailStatusColor == .red)
        #expect(item.outcome == "Failed")
    }

    @Test("A stopped turn stays red")
    func stoppedTurn() {
        #expect(entry([.pending], outcome: "Stopped").detailStatusColor == .red)
    }

    @Test("The host's outcome is stored apart from the step counts")
    func outcomeKeptSeparate() {
        let item = entry([.failed, .pending])
        #expect(item.outcome == nil)
        #expect(item.failedStepCount == 1)
        #expect(item.unconfirmedStepCount == 1)
    }

    @Test("Open work is In progress and its running step is not counted unconfirmed")
    func openWork() {
        let item = entry([.done, .current], complete: false)
        #expect(item.detailStatusText == "In progress")
        #expect(item.unconfirmedStepCount == 0)
    }

    @Test("The list stamp carries the qualifier")
    func stamp() {
        let item = entry([.failed, .done])
        #expect(ProfileView.stamp(for: item).hasPrefix("Complete · 1 step failed · "))
        #expect(!ProfileView.stamp(for: entry([.done])).contains("Complete"))
    }

    @Test("B9: the main row splits outcome, qualifier and time into separate elements")
    func rowElementsSplit() {
        let item = entry([.failed, .done])
        #expect(ProfileView.rowOutcome(for: item) == "Complete")
        #expect(ProfileView.rowQualifier(for: item) == "1 step failed")
        // The time element carries no outcome or qualifier text, and
        // uses the detail's bare lowercase form, not the system format.
        let time = ProfileView.rowTime(for: item)
        #expect(!time.contains("Complete"))
        #expect(!time.contains("failed"))
        #expect(time == time.lowercased())
        #expect(time.hasSuffix("am") || time.hasSuffix("pm"))
        // A host outcome stands alone: no qualifier element.
        let failed = entry([.failed, .pending], outcome: "Failed")
        #expect(ProfileView.rowOutcome(for: failed) == "Failed")
        #expect(ProfileView.rowQualifier(for: failed) == nil)
        // A stopped row keeps its outcome element; time stays separate.
        let stopped = entry([.pending], outcome: "Stopped")
        #expect(ProfileView.rowOutcome(for: stopped) == "Stopped")
        #expect(ProfileView.rowQualifier(for: stopped) == nil)
        // Running work has no outcome element, but its time element
        // is still present, so the time sits in the same place.
        let running = entry([.done, .current], complete: false)
        #expect(ProfileView.rowOutcome(for: running) == nil)
        #expect(ProfileView.rowQualifier(for: running) == nil)
        #expect(!ProfileView.rowTime(for: running).isEmpty)
        // A clean finish: outcome only, no qualifier.
        let clean = entry([.done])
        #expect(ProfileView.rowOutcome(for: clean) == "Complete")
        #expect(ProfileView.rowQualifier(for: clean) == nil)
    }

    @Test("Main row icon symbol separates running, clean and negative states")
    func rowIconStates() {
        // Running: no glyph — the working dots draw themselves.
        #expect(ProfileView.rowIconSymbol(for: entry([.current], complete: false)) == nil)
        // Clean and qualified finishes keep the sparkles.
        #expect(ProfileView.rowIconSymbol(for: entry([.done])) == "sparkles")
        #expect(ProfileView.rowIconSymbol(for: entry([.failed, .done])) == "sparkles")
        // Negative host endings get the exclamation.
        #expect(ProfileView.rowIconSymbol(for: entry([.pending], outcome: "Failed")) == "exclamationmark")
        #expect(ProfileView.rowIconSymbol(for: entry([.pending], outcome: "Stopped")) == "exclamationmark")
        #expect(ProfileView.rowIconSymbol(for: entry([.pending], outcome: "Denied")) == "exclamationmark")
    }

    @Test("Step 3: the main row's VoiceOver label carries title, outcome, qualifier, summary and time")
    func rowAccessibilityLabelCarriesEverything() {
        var item = entry([.failed, .done])
        item.summary = "Did the thing"
        let label = ProfileView.rowAccessibilityLabel(for: item)
        #expect(label.hasPrefix(item.title))
        #expect(label.contains("Complete"))
        #expect(label.contains("1 step failed"))
        #expect(label.contains(item.summary))
        #expect(label.hasSuffix(ProfileView.rowTime(for: item)))
        // A host outcome stands in place of Complete; running work
        // has no outcome segment but keeps title, summary and time.
        let failed = entry([.failed, .pending], outcome: "Failed")
        #expect(ProfileView.rowAccessibilityLabel(for: failed).contains("Failed"))
        let running = entry([.done, .current], complete: false)
        let runningLabel = ProfileView.rowAccessibilityLabel(for: running)
        #expect(runningLabel.hasPrefix(running.title))
        #expect(!runningLabel.contains("Complete"))
        #expect(runningLabel.hasSuffix(ProfileView.rowTime(for: running)))
    }

    @Test("End to end: a turn the host completes with one failed tool reads Complete · 1 step failed")
    func endToEnd() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "terminal", "tool_id": "a"]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "terminal", "tool_id": "a", "result": ["exit_code": 2]]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "Done."]])
        let item = h.presence.activities.first
        #expect(item?.outcome == nil)
        #expect(item?.detailStatusText == "Complete · 1 step failed")
    }
}

@Suite("Host events the app deliberately does not present")
@MainActor
struct UnpresentedEventTests {
    @Test("Sub-agent frames change neither the parent's steps nor its outcome")
    func subagentFramesAreInert() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "delegate_task", "tool_id": "d"]])
        let before = h.presence.activities.first?.steps.map(\.state)
        for kind in ["subagent.spawn_requested", "subagent.start", "subagent.progress", "subagent.tool", "subagent.thinking"] {
            h.chat.handleEvent(["type": kind, "payload": ["goal": "g", "task_count": 2, "task_index": 0, "tool_name": "terminal"]])
        }
        h.chat.handleEvent(["type": "subagent.complete", "payload": ["goal": "g", "task_count": 2, "task_index": 0, "status": "failed"]])
        #expect(h.presence.activities.count == 1)
        #expect(h.presence.activities.first?.steps.map(\.state) == before)
        #expect(h.presence.activities.first?.complete == false)
        h.chat.handleEvent(["type": "tool.complete", "payload": ["name": "delegate_task", "tool_id": "d"]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "ok"]])
        #expect(h.presence.activities.first?.detailStatusText == "Complete")
    }
}

@Suite("Debug sub-agent recorder keeps only what it needs")
struct SubagentRecorderTests {
    @Test("Identity, counts, status and tool name are kept; prompts, summaries and previews are lengths only")
    func keepsOnlyNecessary() {
        let row = DebugSubagentRecorder.sanitized(["type": "subagent.complete", "seq": 7, "payload": [
            "goal": "Reply with ALPHA", "task_count": 2, "task_index": 1, "subagent_id": "sa-1",
            "delegation_id": "d-1", "status": "completed", "duration_seconds": 1.5,
            "summary": "the secret plan", "text": "hidden thoughts", "tool_preview": "rm -rf /",
            "output_tail": [["tool": "terminal", "preview": "password=hunter2"]],
            "files_read": ["/Users/someone/a.txt"], "child_session_id": "c-9",
        ] as [String: Any]]) ?? [:]
        #expect(row["subagent_id"] as? String == "sa-1")
        #expect(row["status"] as? String == "completed")
        #expect(row["summary_len"] as? Int == 15)
        #expect(row["files_read_count"] as? Int == 1)
        #expect(row["has_child_session"] as? Bool == true)
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: row)) ?? Data(), as: UTF8.self)
        for leak in ["secret plan", "hidden thoughts", "rm -rf", "hunter2", "/Users/someone", "output_tail", "child_session_id"] {
            #expect(!text.contains(leak))
        }
    }

    @Test("Credentials, addresses and home paths in a goal are masked and the goal is short")
    func scrubsGoal() {
        let goal = "Use token=abc123 and sk-ABCDEF1234567890 mail me@example.com see /Users/someone/x Bearer eyJhbGciOi.longlonglonglonglonglong"
        let clean = DebugSubagentRecorder.scrub(goal, limit: 80)
        for leak in ["abc123", "sk-ABCDEF", "me@example.com", "/Users/someone", "eyJhbGci"] { #expect(!clean.contains(leak)) }
        #expect(clean.count <= 81)
    }

    @Test("Events that are not delegation are not recorded; delegate_task tool frames carry no arguments")
    func ignoresOthers() {
        #expect(DebugSubagentRecorder.sanitized(["type": "message.delta", "payload": ["text": "hi"]]) == nil)
        #expect(DebugSubagentRecorder.sanitized(["type": "tool.start", "payload": ["name": "terminal"]]) == nil)
        let row = DebugSubagentRecorder.sanitized(["type": "tool.start", "payload": ["name": "delegate_task", "tool_id": "t1", "args": ["goal": "secret"]] as [String: Any]]) ?? [:]
        #expect(row["tool_id"] as? String == "t1")
        #expect(row["args"] == nil)
    }
}

@Suite("Delegated sub-agent tasks")
struct DelegationLedgerTests {
    private func frame(_ ledger: inout DelegationLedger, _ type: String, _ p: [String: Any],
                       at t: TimeInterval = 0, anchor: UUID? = nil, activity: UUID? = nil) {
        ledger.apply("subagent." + type, payload: p, now: Date(timeIntervalSince1970: t), anchor: anchor, activity: activity)
    }
    private let a: [String: Any] = ["goal": "ALPHA", "task_count": 2, "task_index": 0, "subagent_id": "sa-0"]
    private let b: [String: Any] = ["goal": "BETA", "task_count": 2, "task_index": 1, "subagent_id": "sa-1"]

    @Test("A captured two-task delegation: the first frames lack delegation_id, later ones add it; both end completed")
    func capturedShape() {
        var l = DelegationLedger(); let m = UUID()
        frame(&l, "spawn_requested", a, anchor: m); frame(&l, "spawn_requested", b, anchor: m)
        frame(&l, "start", a.merging(["delegation_id": "d1"]) { $1 }, anchor: m)
        frame(&l, "start", b.merging(["delegation_id": "d1"]) { $1 }, anchor: m)
        #expect(l.tasks.count == 2)
        #expect(l.tasks.allSatisfy { $0.state == .running && $0.delegationID == "d1" })
        frame(&l, "complete", a.merging(["status": "completed", "duration_seconds": 3.9, "summary": "ALPHA"]) { $1 }, anchor: m)
        frame(&l, "complete", b.merging(["status": "completed"]) { $1 }, anchor: m)
        #expect(l.tasks(under: m).map(\.state) == [.completed, .completed])
        #expect(DelegationLedger.header(l.tasks) == "2 subagents finished")
    }

    @Test("Every terminal host word ends a task; error counts as failed")
    func terminalWords() {
        let cases: [(String, DelegatedTask.State)] = [("completed", .completed), ("failed", .failed), ("error", .failed),
                                                       ("timeout", .timedOut), ("interrupted", .interrupted)]
        for (word, state) in cases {
            var l = DelegationLedger()
            frame(&l, "start", a); frame(&l, "complete", a.merging(["status": word]) { $1 })
            #expect(l.tasks[0].state == state); #expect(state.isTerminal)
        }
    }

    @Test("A complete frame without a recognised status is unknown, never done")
    func noStatusIsUnknown() {
        var l = DelegationLedger()
        frame(&l, "start", a); frame(&l, "complete", a)
        #expect(l.tasks[0].state == .unknown)
        frame(&l, "spawn_requested", b); frame(&l, "complete", b.merging(["status": "running"]) { $1 })
        #expect(l.tasks[1].state == .unknown)
    }

    @Test("A finished task is never revived by a late frame")
    func terminalIsFinal() {
        var l = DelegationLedger()
        frame(&l, "start", a); frame(&l, "complete", a.merging(["status": "failed"]) { $1 })
        frame(&l, "progress", a); frame(&l, "start", a)
        #expect(l.tasks[0].state == .failed)
    }

    @Test("task_index repeating in a second batch is a new task, not the first one")
    func indexIsPerBatch() {
        var l = DelegationLedger()
        let one: [String: Any] = ["goal": "one", "task_count": 1, "task_index": 0]
        frame(&l, "start", one); frame(&l, "complete", one.merging(["status": "completed"]) { $1 })
        frame(&l, "start", ["goal": "two", "task_count": 1, "task_index": 0])
        #expect(l.tasks.count == 2)
        #expect(l.tasks.map(\.state) == [.completed, .running])
        #expect(Set(l.tasks.map(\.batch)).count == 2)
        #expect(Set(l.tasks.map(\.id)).count == 2)
    }

    @Test("Different delegation ids are different batches even when indexes match and ids are missing")
    func delegationIdsSeparate() {
        var l = DelegationLedger()
        frame(&l, "start", ["goal": "x", "task_index": 0, "delegation_id": "d1"])
        frame(&l, "start", ["goal": "y", "task_index": 0, "delegation_id": "d2"])
        #expect(l.tasks.count == 2)
    }

    @Test("Two children with the same subagent id from the host are one task")
    func sameID() {
        var l = DelegationLedger()
        frame(&l, "start", a); frame(&l, "tool", a.merging(["tool_name": "terminal", "tool_count": 1]) { $1 })
        #expect(l.tasks.count == 1); #expect(l.tasks[0].lastTool == "terminal"); #expect(l.tasks[0].toolCount == 1)
    }

    @Test("Frames from an older host with no identity still keep tasks apart by index within the batch")
    func noIdentity() {
        var l = DelegationLedger()
        frame(&l, "start", ["goal": "p", "task_index": 0]); frame(&l, "start", ["goal": "q", "task_index": 1])
        frame(&l, "complete", ["goal": "p", "task_index": 0, "status": "failed"])
        #expect(l.tasks.map(\.state) == [.failed, .running])
    }

    @Test("Losing the connection turns live tasks unknown and leaves finished ones alone")
    func connectionLost() {
        var l = DelegationLedger()
        frame(&l, "start", a); frame(&l, "start", b); frame(&l, "complete", b.merging(["status": "completed"]) { $1 })
        l.connectionLost()
        #expect(l.tasks.map(\.state) == [.unknown, .completed])
        #expect(DelegationLedger.header(l.tasks) == "2 subagents ended · 1 outcome unknown")
    }

    @Test("The roster keeps listed children live, ends unlisted ones as unknown, and adopts ones never seen")
    func roster() {
        var l = DelegationLedger(); let m = UUID()
        frame(&l, "start", a, anchor: m); frame(&l, "start", b, anchor: m)
        l.reconcile(roster: [["subagent_id": "sa-0", "status": "running", "tool_count": 3, "last_tool": "terminal"],
                             ["subagent_id": "sa-9", "goal": "elsewhere", "status": "running"]], anchor: m)
        #expect(l.tasks.first { $0.id == "sa-0" }?.state == .running)
        #expect(l.tasks.first { $0.id == "sa-0" }?.toolCount == 3)
        #expect(l.tasks.first { $0.id == "sa-1" }?.state == .unknown)
        #expect(l.tasks.first { $0.id == "sa-9" }?.goal == "elsewhere")
    }

    @Test("A roster never revives a finished task or invents a finish")
    func rosterHonest() {
        var l = DelegationLedger()
        frame(&l, "start", a); frame(&l, "complete", a.merging(["status": "failed"]) { $1 })
        l.reconcile(roster: [["subagent_id": "sa-0", "status": "running"]], anchor: nil)
        #expect(l.tasks[0].state == .failed)
    }

    @Test("Header wording: working count and elapsed, plural, and mixed endings")
    func headers() {
        var l = DelegationLedger()
        frame(&l, "start", a, at: 100); frame(&l, "start", b, at: 100)
        #expect(DelegationLedger.header(l.tasks, now: Date(timeIntervalSince1970: 114)) == "2 subagents working · 14s")
        frame(&l, "complete", a.merging(["status": "failed"]) { $1 })
        #expect(DelegationLedger.header(l.tasks, now: Date(timeIntervalSince1970: 114)) == "1 subagent working · 14s")
        frame(&l, "complete", b.merging(["status": "interrupted"]) { $1 })
        #expect(DelegationLedger.header(l.tasks) == "2 subagents ended · 1 failed, 1 interrupted")
    }

    @Test("Children sit under their parent, batches in order")
    func ordering() {
        var l = DelegationLedger()
        frame(&l, "start", ["goal": "child", "task_index": 1, "subagent_id": "c", "parent_id": "p", "depth": 1])
        frame(&l, "start", ["goal": "parent", "task_index": 0, "subagent_id": "p"])
        #expect(DelegationLedger.ordered(l.tasks).map(\.goal) == ["parent", "child"])
    }

    @Test("Children are separate from the parent: frames leave the parent's outcome and steps alone, and cards follow a reload")
    func separateAndReanchored() {
        var l = DelegationLedger(); let old = UUID(), new = UUID()
        frame(&l, "start", a, anchor: old, activity: UUID())
        l.reanchor(keeping: [new], to: new)
        #expect(l.tasks(under: new).count == 1)
        l.reanchor(keeping: [new], to: UUID())
        #expect(l.tasks(under: new).count == 1)
    }

    @Test("Subtitles say only what the host said")
    func subtitles() {
        var l = DelegationLedger()
        frame(&l, "start", a); #expect(DelegationLedger.subtitle(l.tasks[0]) == nil)
        frame(&l, "tool", a.merging(["tool_name": "terminal"]) { $1 }); #expect(DelegationLedger.subtitle(l.tasks[0]) == "Using terminal")
        frame(&l, "complete", a.merging(["status": "timeout", "duration_seconds": 2.0]) { $1 })
        #expect(DelegationLedger.subtitle(l.tasks[0]) == "Timed out · 2.0s")
    }

    @Test("Captured on device: Stop interrupts the parent turn, yet both children later report completed; the card follows the children's own words")
    func stoppedParentChildrenFinish() {
        var l = DelegationLedger(); let m = UUID()
        let ids = ["e8590101", "60f4c38a"]
        for (i, id) in ids.enumerated() {
            frame(&l, "spawn_requested", ["goal": "count", "task_count": 2, "task_index": i, "subagent_id": id, "tool_count": 0], anchor: m)
        }
        for (i, id) in ids.enumerated() {
            frame(&l, "start", ["goal": "count", "task_count": 2, "task_index": i, "subagent_id": id, "delegation_id": "33ce88b3"], anchor: m)
            frame(&l, "thinking", ["goal": "count", "task_count": 2, "task_index": i, "subagent_id": id, "delegation_id": "33ce88b3"], anchor: m)
        }
        // The parent's turn was interrupted here; no frame says anything about the children.
        #expect(l.tasks.allSatisfy { $0.state == .running })
        for (i, id) in ids.enumerated() {
            frame(&l, "thinking", ["goal": "count", "task_count": 2, "task_index": i, "subagent_id": id, "delegation_id": "33ce88b3"], anchor: m)
            frame(&l, "complete", ["goal": "count", "task_count": 2, "task_index": i, "subagent_id": id, "delegation_id": "33ce88b3",
                                   "status": "completed", "duration_seconds": 3.3, "tool_count": 0], anchor: m)
        }
        #expect(l.tasks.map(\.state) == [.completed, .completed])
        #expect(DelegationLedger.header(l.tasks) == "2 subagents finished")
    }
}

@Suite("Conversation follow rules")
struct ConversationFollowTests {
    @Test("His own message always goes to the bottom; a reply moves only a reader who is following")
    func arrivals() {
        #expect(ConversationFollow.arrival(isUser: true, following: false) == .toBottom)
        #expect(ConversationFollow.arrival(isUser: true, following: true) == .toBottom)
        #expect(ConversationFollow.arrival(isUser: false, following: true) == .toBottom)
        #expect(ConversationFollow.arrival(isUser: false, following: false) == .stay)
    }

    @Test("A reply is pinned from its top only when it outgrows the screen, once, and never under the reader's finger")
    func topPin() {
        #expect(ConversationFollow.shouldPinTop(responseHeight: 900, visibleHeight: 600, alreadyHandled: false, readerScrolling: false))
        #expect(!ConversationFollow.shouldPinTop(responseHeight: 500, visibleHeight: 600, alreadyHandled: false, readerScrolling: false))
        #expect(!ConversationFollow.shouldPinTop(responseHeight: 900, visibleHeight: 600, alreadyHandled: true, readerScrolling: false))
        #expect(!ConversationFollow.shouldPinTop(responseHeight: 900, visibleHeight: 600, alreadyHandled: false, readerScrolling: true))
        #expect(!ConversationFollow.shouldPinTop(responseHeight: 900, visibleHeight: 0, alreadyHandled: false, readerScrolling: false))
    }

    @Test("The pin's anchor sits under the header and never past the middle of the screen")
    func anchor() {
        #expect(ConversationFollow.topAnchor(containerHeight: 1000).y == 0.15)
        #expect(ConversationFollow.topAnchor(containerHeight: 200).y == 0.5)
        #expect(ConversationFollow.topAnchor(containerHeight: 0) == .top)
    }

    @Test("The hold that protects a top pin releases when the reader touches the thread or has plainly left the bottom")
    func hold() {
        #expect(!ConversationFollow.holdReleased(distanceFromBottom: 0, readerScrolling: false))
        #expect(!ConversationFollow.holdReleased(distanceFromBottom: 30, readerScrolling: false))
        #expect(ConversationFollow.holdReleased(distanceFromBottom: 200, readerScrolling: false))
        #expect(ConversationFollow.holdReleased(distanceFromBottom: 0, readerScrolling: true))
    }
}

@Suite("Streaming word fade timing")
struct RevealClockTests {
    @Test("New words are stamped in order, a few milliseconds apart, and fade over 300 ms")
    func stagger() {
        var c = RevealClock()
        c.sync(text: "one two three", now: 10)
        #expect(c.count == 13)
        #expect(c.alpha(at: 0, now: 10) == 0)
        #expect(abs(c.alpha(at: 0, now: 10.15) - 0.5) < 0.001)
        #expect(c.alpha(at: 0, now: 10.3) == 1)
        // "three" starts after "one" and "two" by two steps.
        #expect(c.alpha(at: 8, now: 10.03) < c.alpha(at: 0, now: 10.03))
        #expect(c.alpha(at: 12, now: 10.5) == 1)
        #expect(!c.isSettled(at: 10.1)); #expect(c.isSettled(at: 10.4))
    }

    @Test("Text that was already there never fades again when more arrives")
    func noReplay() {
        var c = RevealClock()
        c.sync(text: "hello world", now: 5)
        c.sync(text: "hello world and more", now: 6)
        #expect(c.alpha(at: 0, now: 6) == 1)
        #expect(c.alpha(at: 11, now: 6) == 1)      // the space after "world" belongs to the old stamp
        #expect(c.alpha(at: 12, now: 6) == 0)      // "and" starts now
    }

    @Test("A word split across two commits keeps one start")
    func splitWord() {
        var c = RevealClock()
        c.sync(text: "hel", now: 1)
        c.sync(text: "hello", now: 1.2)
        #expect(c.alpha(at: 4, now: 1.3) == c.alpha(at: 0, now: 1.3))
    }

    @Test("A long text that arrives at once, such as a reload, does not animate")
    func longInitial() {
        var c = RevealClock()
        let text = Array(repeating: "word", count: 40).joined(separator: " ")
        c.sync(text: text, now: 3)
        #expect(c.alpha(at: 0, now: 3) == 1)
        #expect(c.alpha(at: text.count - 1, now: 3) == 1)
        #expect(c.isSettled(at: 3))
    }

    @Test("A short first commit still fades, and a trimmed final text only shortens the record")
    func shortAndTrim() {
        var c = RevealClock()
        c.sync(text: "Hi there\n", now: 2)
        #expect(c.alpha(at: 0, now: 2) == 0)
        c.sync(text: "Hi there", now: 2.5)
        #expect(c.count == 8)
        #expect(c.alpha(at: 0, now: 2.5) == 1)
    }

    @Test("A burst plays out as one sweep in reading order, never all at once")
    func sweep() {
        var c = RevealClock()
        c.sync(text: "a b c d e f g h i j k l m n o p q r s t", now: 0)
        // Twenty words, one front: each word starts after the one before it.
        var last = -1.0
        for i in stride(from: 0, to: 39, by: 2) {
            let start = c.alpha(at: i, now: 0.05) // monotone: later words are never further along
            #expect(last < 0 || start <= last + 0.0001)
            last = start
        }
        #expect(c.alpha(at: 38, now: 0.3) < c.alpha(at: 0, now: 0.3))
        #expect(c.isSettled(at: 1.1))
    }

    @Test("A backlog is sped up so the front never trails more than the lag bound")
    func backlog() {
        var c = RevealClock()
        c.sync(text: "start", now: 0)
        let big = Array(repeating: "word", count: 300).joined(separator: " ")
        c.sync(text: "start " + big, now: 1)
        #expect(c.frontier - 1 <= RevealClock.maxLag + 0.01)
        // Another burst while the first is still playing queues behind it.
        let before = c.frontier
        c.sync(text: "start " + big + " more words here", now: 1.1)
        #expect(c.frontier >= before)
    }

    @Test("Continuous rapid bursts and extra whitespace never invert timestamps or exceed the queue budget")
    func repeatedBurstBound() {
        var c = RevealClock()
        var text = "start"
        c.sync(text: text, now: 10)
        for i in 1...8 {
            let now = 10 + Double(i) * 0.02
            text += "  " + Array(repeating: "word ", count: 650).joined()
            c.sync(text: text, now: now)
            #expect(c.frontier <= now + RevealClock.maxLag + 0.0001, "A burst escaped the reveal lag budget")
            #expect(zip(c.starts, c.starts.dropFirst()).allSatisfy { $0.0 <= $0.1 }, "Queued whitespace moved the reveal backwards")
            #expect(c.revealedCount(at: now + RevealClock.maxLag + 0.001) == text.count)
        }
    }

    @Test("Equal-length rewritten suffixes receive their own timing and a removed tail does not delay settlement")
    func rewrittenSuffix() {
        var c = RevealClock()
        c.sync(text: "stable old tail", now: 10)
        let prefix = Array(c.starts.prefix(7))
        c.sync(text: "stable new tail", now: 11)
        #expect(Array(c.starts.prefix(7)) == prefix)
        #expect(c.starts[7] == 11)
        c.sync(text: "stable", now: 11.01)
        #expect(c.isSettled(at: 11.01))
        #expect(c.count == 6)
        c.sync(text: "stable now", now: 12)
        #expect(c.starts[7] == 12)
    }

    @Test("Source timing ranges preserve Unicode graphemes, paragraph boundaries and the entire visible prefix")
    func sourceRanges() {
        var c = RevealClock()
        let text = "office 👩‍💻\nسڵاو e\u{301}"
        c.sync(text: text, now: 10)
        let ranges = c.textRanges(base: 0, count: text.count, now: 10.01)
        #expect(ranges.reduce(0) { $0 + $1.length } == text.count)
        var index = 0
        for range in ranges {
            for i in index..<(index + range.length) { #expect(range.start == c.starts[i]) }
            index += range.length
        }
        let settled = c.textRanges(base: 0, count: text.count, now: 20)
        #expect(settled == [RevealTextRange(length: text.count, start: nil)])
        let offset = 7
        let sliced = c.textRanges(base: offset, count: 1, now: 10.01)
        #expect(sliced.first?.start == c.starts[offset])
    }

    @Test("Haptic ticks follow the front: words that began in a window, none for settled or restored text")
    func ticks() {
        var c = RevealClock()
        c.sync(text: "one two three four", now: 10)
        #expect(c.wordStarts(after: 9, upTo: 10.2) == 4)
        #expect(c.wordStarts(after: 10.2, upTo: 11) == 0)
        var restored = RevealClock()
        restored.sync(text: Array(repeating: "w", count: 50).joined(separator: " "), now: 10)
        #expect(restored.wordStarts(after: 9, upTo: 11) == 0)
    }
}

@MainActor
@Suite("Streaming commits")
struct StreamingCommitTests {
    private func delta(_ h: ChatHarness, _ s: String) {
        h.chat.handleEvent(["type": "message.delta", "payload": ["text": s]])
    }

    @Test("Interactive opening text has a bounded lookahead, then normal commits; completion flushes all remaining text")
    func throttled() async {
        let h = ChatHarness()
        // The host explicitly expects a conversational reply. Its ordinary
        // text must still stream after the opening classification gate.
        h.chat.handleEvent(["type": "message.start", "payload": ["reply_expected": true]])
        delta(h, "Hel")
        #expect(h.messages.last?.text == "")                // classification lookahead, not a trailing debounce
        for w in ["lo ", "there ", "my ", "friend"] { delta(h, w) }
        #expect(h.messages.last?.text == "")
        // Poll the real commit path with a deadline, not a fragile exact sleep.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while h.messages.last?.text != "Hello there my friend", ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(h.messages.last?.text == "Hello there my friend")
        delta(h, " and more")
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "Hello there my friend and more"]])
        #expect(h.messages.last?.text == "Hello there my friend and more")
    }

    @Test("Unclassified background text never flashes before a silence verdict")
    func unknownDeliveryGate() async {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": [:]])
        delta(h, "The scheduled check found nothing.")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(h.messages.last?.text == "")
        delta(h, "\n\n[SI")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(h.messages.last?.text == "")
        delta(h, "LENT]")
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "The scheduled check found nothing.\n\n[SILENT]"]])
        #expect(h.messages.isEmpty)

        // The same unknown origin may have a useful result. It must appear
        // on completion, not be discarded simply because its origin is unknown.
        h.chat.handleEvent(["type": "message.start", "payload": [:]])
        delta(h, "Your report is ready.")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(h.messages.last?.text == "")
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete", "text": "Your report is ready."]])
        #expect(h.messages.map(\.text) == ["Your report is ready."])
    }

    @Test("Ending the reply flushes text still waiting for the gate")
    func flushOnEnd() async {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": [:]])
        delta(h, "A")
        delta(h, "B"); delta(h, "C")
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete"]])
        #expect(h.messages.last?.text == "ABC")
    }
}

@MainActor
@Suite("Background delegation notices")
struct DelegationNoticeTests {
    static let report = "[ASYNC DELEGATION BATCH COMPLETE]\nTask 1: ALPHA\nInstruction: tell the user both words"
    static func row(kind: String?, role: String = "user") -> [String: Any] {
        var r: [String: Any] = ["role": role, "text": report, "content": report, "messageId": "m1"]
        if let kind { r["display_kind"] = kind }
        if kind == DelegationCompletion.displayKind {
            r["display_metadata"] = ["display_text": "Subagent Tasks Completed: ALPHA; BETA (2 tasks)", "delegation_id": "deleg_1",
                                     "task_count": 2, "completed_count": 2, "failed_count": 0, "duration_seconds": 3.9]
        }
        return r
    }

    @Test("The structured kind makes a card, never a user message, and keeps the whole report")
    func historyRow() throws {
        let m = try #require(HermesChat.chatMessage(from: Self.row(kind: DelegationCompletion.displayKind)))
        #expect(!m.isUser)
        #expect(m.text == "Subagent Tasks Completed: ALPHA; BETA (2 tasks)")
        let c = try #require(m.completion)
        #expect(c.report == Self.report)
        #expect(c.delegationID == "deleg_1")
        #expect(c.summary == "2 tasks · 3.9s")
    }

    @Test("The same words without the structured kind are not reclassified")
    func prefixAloneIsNothing() throws {
        let m = try #require(HermesChat.chatMessage(from: Self.row(kind: nil)))
        #expect(m.isUser); #expect(m.completion == nil)
        // The host's own bookkeeping kinds are not his words and not cards.
        #expect(HermesChat.chatMessage(from: Self.row(kind: "model_switch")) == nil)
    }

    @Test("A notice with no metadata still shows as a plain card with a fallback title")
    func bareKind() throws {
        let m = try #require(HermesChat.chatMessage(from: ["role": "user", "content": "x", "display_kind": DelegationCompletion.displayKind]))
        #expect(m.completion?.title == DelegationCompletion.fallbackTitle)
        #expect(m.completion?.summary == nil)
    }

    @Test("Counts are bounded and failures are named")
    func counts() {
        let c = DelegationCompletion.from(row: ["display_kind": DelegationCompletion.displayKind, "content": "r",
            "display_metadata": ["task_count": 5000, "failed_count": 2, "duration_seconds": -1]])
        #expect(c?.taskCount == 999); #expect(c?.duration == nil); #expect(c?.summary == "999 tasks · 2 failed")
    }

    @Test("Live: a completion frame records the work in Activity and leaves no bubble")
    func live() async throws {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": ["display_kind": DelegationCompletion.displayKind,
            "display_text": "Subagent Task Completed: ALPHA", "text": Self.report]])
        #expect(h.messages.allSatisfy { $0.completion == nil }, "the host's notice is not a chat bubble")
        h.chat.handleEvent(["type": "message.delta", "payload": ["text": "Both words: ALPHA, BETA"]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "complete"]])
        #expect(h.messages.count == 1)
        #expect(h.messages.first?.text == "Both words: ALPHA, BETA")
        #expect(h.messages.first?.completion == nil)
        let entry = try #require(h.presence.activities.first)
        #expect(entry.work?.completionKind == DelegationCompletion.displayKind)
        #expect(entry.work?.completionReport == Self.report)
    }

    @Test("An ordinary message.start adds no card")
    func ordinaryStart() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": [:]])
        #expect(h.messages.allSatisfy { $0.completion == nil })
    }

    @Test("The ledger recognises its own delegation by id only")
    func coverage() {
        var l = DelegationLedger()
        l.apply("subagent.start", payload: ["goal": "g", "task_index": 0, "subagent_id": "s", "delegation_id": "deleg_1"],
                now: Date(), anchor: nil, activity: nil)
        #expect(l.shows(delegation: "deleg_1"))
        #expect(!l.shows(delegation: "deleg_2")); #expect(!l.shows(delegation: nil))
    }
}

@MainActor
@Suite("Conversation layout")
struct ConversationLayoutTests {
    private func msg(_ user: Bool, _ at: TimeInterval?, notice: Bool = false) -> ChatMessage {
        var m = ChatMessage(isUser: user, text: "x")
        m.sentAt = at.map { Date(timeIntervalSince1970: $0) }
        if notice { m.completion = DelegationCompletion(title: "t", report: "r") }
        return m
    }
    private let h = 3600.0

    @Test("The marker rule: the first message with a time, then at least four hours after the previous marker")
    func markerRule() {
        let t0 = Date(timeIntervalSince1970: 1000)
        #expect(ConversationLayout.needsMarker(at: t0, after: nil))
        #expect(!ConversationLayout.needsMarker(at: t0.addingTimeInterval(4 * h - 1), after: t0))
        #expect(ConversationLayout.needsMarker(at: t0.addingTimeInterval(4 * h), after: t0))
    }

    @Test("The gap is measured from the previous marker, not the previous message")
    func fromMarker() {
        let items = ConversationLayout.items(for: [msg(true, 0), msg(false, 3 * h), msg(true, 5 * h), msg(false, 6 * h)])
        #expect(items.map { $0.marker != nil } == [true, false, true, false])
        // 6h is only 1h after the marker at 5h; it is 3h after the message at 3h.
    }

    @Test("A marker ends the run, and a run keeps one sender")
    func runs() {
        let items = ConversationLayout.items(for: [msg(true, 0), msg(true, 60), msg(true, 120), msg(false, 180), msg(true, 5 * h + 300)])
        #expect(items.map(\.position) == [.first, .middle, .last, .solo, .solo])
        #expect(items.map(\.topSpacing) == [16, 4, 4, 16, 16])
    }

    @Test("Same sender across a marker is two runs")
    func markerSplits() {
        let items = ConversationLayout.items(for: [msg(false, 0), msg(false, 60), msg(false, 5 * h)])
        #expect(items.map(\.position) == [.first, .last, .solo])
    }

    @Test("Messages with no host time get no marker and still group")
    func noTime() {
        let items = ConversationLayout.items(for: [msg(true, nil), msg(true, nil), msg(false, nil)])
        #expect(items.allSatisfy { $0.marker == nil })
        #expect(items.map(\.position) == [.first, .last, .solo])
    }

    @Test("A notice is its own row: it joins no run and breaks the one around it")
    func notices() {
        let items = ConversationLayout.items(for: [msg(false, 0), msg(false, 1, notice: true), msg(false, 2)])
        #expect(items.map(\.position) == [.solo, .solo, .solo])
        #expect(items.map(\.topSpacing) == [16, 16, 16])
    }

    @Test("Host row times read as seconds or milliseconds, and absent ones stay absent")
    func rowTime() {
        #expect(HermesChat.rowTime(["timestamp": 1_800_000_000.5])?.timeIntervalSince1970 == 1_800_000_000.5)
        #expect(HermesChat.rowTime(["timestamp": 1_800_000_000_000.0])?.timeIntervalSince1970 == 1_800_000_000)
        #expect(HermesChat.rowTime([:]) == nil)
        #expect(HermesChat.rowTime(["timestamp": 0]) == nil)
        let m = HermesChat.chatMessage(from: ["role": "user", "content": "hi", "timestamp": 1_800_000_000.0])
        #expect(m?.sentAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(HermesChat.chatMessage(from: ["role": "user", "content": "hi"])?.sentAt == nil)
    }

    @Test("Label wording: today shows the time, yesterday says so")
    func label() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Amsterdam")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(TimestampLabel.text(for: now, now: now, calendar: cal) == now.formatted(date: .omitted, time: .shortened))
        #expect(TimestampLabel.text(for: now.addingTimeInterval(-86400), now: now, calendar: cal).hasPrefix("Yesterday"))
    }
}

@MainActor
@Suite("Reload keeps the conversation steady")
struct ConversationMergeTests {
    private func host(_ user: Bool, _ text: String, _ id: String) -> ChatMessage {
        var m = ChatMessage(isUser: user, text: text); m.serverID = id; m.sentAt = nil; return m
    }
    private func local(_ user: Bool, _ text: String) -> ChatMessage { ChatMessage(isUser: user, text: text) }

    @Test("Recent desktop history fills the gap before an already-streaming reply without losing old rows")
    func desktopPromptBeforeActiveReply() {
        let old = host(true, "Earlier", "old"), anchor = host(false, "Earlier answer", "anchor")
        let active = local(false, "Partial response")
        let remote = host(true, "From desktop", "remote")
        let final = host(false, "Final response", "final")
        let merged = ConversationMerge.mergeRecent(current: [old, anchor, active], incoming: [anchor, remote, final], streamingID: active.id)
        #expect(merged.map(\.id) == [old.id, anchor.id, remote.id, active.id])
        #expect(merged.last?.text == "Partial response")
        #expect(ConversationMerge.isUnchanged(ConversationMerge.mergeRecent(current: merged, incoming: [anchor, remote, final], streamingID: active.id), merged))
    }

    @Test("A missing desktop prompt lands before the completed local reply, preserving its identity")
    func desktopPromptBeforeUnstampedReply() {
        let anchor = host(false, "Earlier answer", "anchor")
        let localReply = local(false, "Final response")
        let remote = host(true, "From desktop", "remote")
        let final = host(false, "Final response", "final")
        let merged = ConversationMerge.mergeRecent(current: [anchor, localReply], incoming: [anchor, remote, final], streamingID: nil)
        #expect(merged.map(\.id) == [anchor.id, remote.id, localReply.id])
        #expect(merged.last?.serverID == "final")
    }

    @Test("A fast desktop reply that is already stamped cannot hide its missing prompt before the first shared row")
    func fastDesktopTurnWithStampedReply() {
        let prior = host(false, "Earlier answer", "prior")
        let reply = host(false, "Quick answer", "final")
        let remote = host(true, "Desktop prompt", "remote")
        let page = [remote, reply]
        let current = [prior, reply]
        let merged = ConversationMerge.mergeRecent(current: current, incoming: page, streamingID: nil, replyAnchorID: reply.id)
        #expect(merged.map(\.id) == [prior.id, remote.id, reply.id])
        #expect(ConversationMerge.isUnchanged(ConversationMerge.mergeRecent(current: merged, incoming: page, streamingID: nil, replyAnchorID: reply.id), merged))
        #expect(ConversationMerge.isUnchanged(ConversationMerge.mergeRecent(current: current, incoming: page, streamingID: nil, replyAnchorID: prior.id), current))
        let localPrompt = local(true, "Desktop prompt")
        let echoed = ConversationMerge.mergeRecent(current: [prior, localPrompt, reply], incoming: page, streamingID: nil, replyAnchorID: reply.id)
        #expect(echoed.map(\.id) == [prior.id, localPrompt.id, reply.id])
        #expect(echoed[1].serverID == "remote")
    }

    @Test("Stale, empty, reversed and repeated recent pages cannot remove or reorder the existing conversation")
    func recentPageSafety() {
        let a = host(true, "Earlier", "a"), b = host(false, "Answer", "b")
        let current = [a, b]
        for page in [[], [host(false, "Unknown old row", "x")], [b, a], [a, a, b]] {
            #expect(ConversationMerge.isUnchanged(ConversationMerge.mergeRecent(current: current, incoming: page, streamingID: nil), current))
        }
        let new = host(true, "New", "c")
        let merged = ConversationMerge.mergeRecent(current: current, incoming: [b, new, new], streamingID: nil)
        #expect(merged.map(\.serverID) == ["a", "b", "c"])
    }

    @Test("Recent echo reconciliation preserves local IDs, quotes and pending requests")
    func recentEchoPreservesIdentity() {
        let anchor = host(false, "Earlier", "a")
        var sent = local(true, "Sent here"); sent.quoted = "Quote"
        var ask = local(false, ""); ask.request = PendingRequest(kind: .approval, envelopeID: "env", requestID: "req")
        let echo = host(true, "Sent here", "b")
        let merged = ConversationMerge.mergeRecent(current: [anchor, sent, ask], incoming: [anchor, echo], streamingID: nil)
        #expect(merged.map(\.id) == [anchor.id, sent.id, ask.id])
        #expect(merged[1].serverID == "b")
        #expect(merged[1].quoted == "Quote")
        #expect(merged[2].request == ask.request)
    }

    @Test("A settled question stays where it was asked when the host's transcript comes back")
    func questionKeepsItsPlace() {
        let u = host(true, "go", "1"), a1 = host(false, "Asking.", "2")
        var q1 = local(false, ""); q1.request = PendingRequest(kind: .clarify, envelopeID: "e1", requestID: "e1")
        let a2 = host(false, "Next one.", "3")
        var q2 = local(false, ""); q2.request = PendingRequest(kind: .clarify, envelopeID: "e2", requestID: "e2")
        let a3 = host(false, "Done.", "4")
        let current = [u, a1, q1, a2, q2, a3]
        let merged = ConversationMerge.merge(current: current,
            incoming: [host(true, "go", "1"), host(false, "Asking.", "2"), host(false, "Next one.", "3"), host(false, "Done.", "4")], streamingID: nil)
        #expect(merged.map(\.id) == current.map(\.id))
        #expect(ConversationMerge.isUnchanged(merged, current))
        // Twice over, nothing moves or doubles.
        let again = ConversationMerge.merge(current: merged, incoming: [host(true, "go", "1"), host(false, "Asking.", "2"), host(false, "Next one.", "3"), host(false, "Done.", "4")], streamingID: nil)
        #expect(again.map(\.id) == current.map(\.id))
    }

    @Test("Rows the screen already holds keep their identity when the host sends them again")
    func identityIsStable() {
        let a = host(true, "hi", "1"), b = host(false, "hello", "2")
        let merged = ConversationMerge.merge(current: [a, b], incoming: [host(true, "hi", "1"), host(false, "hello", "2")], streamingID: nil)
        #expect(merged.map(\.id) == [a.id, b.id])
        #expect(ConversationMerge.isUnchanged(merged, [a, b]))
    }

    @Test("A message just sent, not yet stored by the host, does not vanish and is not doubled when it arrives")
    func optimisticSend() {
        let a = host(true, "hi", "1"), b = host(false, "hello", "2")
        let sent = local(true, "and the budget?")
        let before = ConversationMerge.merge(current: [a, b, sent], incoming: [host(true, "hi", "1"), host(false, "hello", "2")], streamingID: nil)
        #expect(before.map(\.id) == [a.id, b.id, sent.id])
        let after = ConversationMerge.merge(current: before, incoming: [host(true, "hi", "1"), host(false, "hello", "2"), host(true, "and the budget?", "3")], streamingID: nil)
        #expect(after.count == 3)
        #expect(after[2].id == sent.id); #expect(after[2].serverID == "3")
    }

    @Test("A reply written here is matched to the host's copy, not appended twice")
    func streamedReply() {
        let q = host(true, "q", "1"), r = local(false, "Answer.")
        let merged = ConversationMerge.merge(current: [q, r], incoming: [host(true, "q", "1"), host(false, "Answer.", "2")], streamingID: nil)
        #expect(merged.count == 2); #expect(merged[1].id == r.id); #expect(merged[1].serverID == "2")
    }

    @Test("Repeated identical prompts match in order, not all to the first")
    func repeatedPrompts() {
        let a = local(true, "ok"), b = local(true, "ok")
        let merged = ConversationMerge.merge(current: [a, b], incoming: [host(true, "ok", "1"), host(true, "ok", "2")], streamingID: nil)
        #expect(merged.map(\.id) == [a.id, b.id]); #expect(merged.map(\.serverID) == ["1", "2"])
    }

    @Test("Quotes, reactions and cards that live only on the phone survive a reload")
    func phoneOnlyPartsSurvive() {
        var a = host(true, "hi", "1"); a.quoted = "earlier"; a.userReaction = "👍"
        var r = host(false, "x", "2"); r.sources = [Source(site: "a", title: "b", url: "https://c")]
        let merged = ConversationMerge.merge(current: [a, r], incoming: [host(true, "hi", "1"), host(false, "x", "2")], streamingID: nil)
        #expect(merged[0].quoted == "earlier"); #expect(merged[0].userReaction == "👍"); #expect(merged[1].sources.count == 1)
    }

    @Test("The host's text wins, except for the reply being written right now")
    func hostTextWins() {
        let a = host(false, "old", "1"), live = local(false, "partial wor")
        let merged = ConversationMerge.merge(current: [a, live], incoming: [host(false, "new", "1")], streamingID: live.id)
        #expect(merged[0].text == "new"); #expect(merged[1].id == live.id); #expect(merged[1].text == "partial wor")
    }

    @Test("A question still waiting stays, and what the host no longer has goes")
    func requestsStayGoneRowsGo() {
        var ask = local(false, "Allow?"); ask.request = PendingRequest(kind: .approval, envelopeID: "e", requestID: "r")
        let gone = host(false, "removed upstream", "9")
        let merged = ConversationMerge.merge(current: [gone, ask], incoming: [host(true, "hi", "1")], streamingID: nil)
        #expect(merged.count == 2); #expect(merged.last?.id == ask.id); #expect(!merged.contains { $0.serverID == "9" })
    }

    @Test("A delegation notice made live is the same one the host later lists")
    func noticeNotDoubled() {
        var live = local(false, "Subagent Tasks Completed")
        live.completion = DelegationCompletion(title: "Subagent Tasks Completed", report: "r", delegationID: nil)
        var row = host(false, "Subagent Tasks Completed", "5")
        row.completion = DelegationCompletion(title: "Subagent Tasks Completed", report: "r", delegationID: "d1")
        let merged = ConversationMerge.merge(current: [live], incoming: [row], streamingID: nil)
        #expect(merged.count == 1); #expect(merged[0].id == live.id); #expect(merged[0].completion?.delegationID == "d1")
    }

    @Test("A host echo names the path and keeps the words and bytes the phone had")
    func hostEchoKeepsLocalContent() throws {
        var localAttachment = MessageAttachment(kind: .file, name: "plan.txt", path: "", content: "local words",
                                                tokens: nil, isPaste: false)
        var local = ChatMessage(isUser: true, text: "Summarize the plan")
        local.attachments = [localAttachment]

        var host = ChatMessage(isUser: true, text: "Summarize the plan")
        host.serverID = "s1"
        host.attachments = [MessageAttachment(kind: .file, name: "plan.txt", path: "/uploads/plan.txt",
                                             content: nil, tokens: 12, isPaste: false)]

        let merged = ConversationMerge.merge(current: [local], incoming: [host], streamingID: nil)
        #expect(merged.count == 1)
        #expect(merged[0].id == local.id)
        #expect(merged[0].attachments.count == 1)
        let attachment = try #require(merged[0].attachments.first)
        #expect(attachment.path == "/uploads/plan.txt")
        #expect(attachment.content == "local words")
        #expect(attachment.tokens == 12)
        #expect(attachment.id == localAttachment.id)
    }

    @Test("A host echo adopts a picture's path and keeps the bytes this phone sent")
    func hostEchoKeepsPictureMemory() throws {
        var localAttachment = MessageAttachment(kind: .image, name: "a.png", path: "", content: nil,
                                                tokens: nil, isPaste: false)
        localAttachment.memoryKey = "local:picture"
        var local = ChatMessage(isUser: true, text: "look at this")
        local.attachments = [localAttachment]

        var host = ChatMessage(isUser: true, text: "look at this")
        host.serverID = "s2"
        host.attachments = [MessageAttachment(kind: .image, name: "a.png", path: "/images/a.png",
                                             content: nil, tokens: nil, isPaste: false)]

        let merged = ConversationMerge.merge(current: [local], incoming: [host], streamingID: nil)
        #expect(merged.count == 1)
        let attachment = try #require(merged[0].attachments.first)
        #expect(attachment.path == "/images/a.png")
        #expect(attachment.memoryKey == "local:picture")
        #expect(attachment.id == localAttachment.id)
    }

    @Test("Equal captions under different pictures stay two messages")
    func equalCaptionsStaySeparate() throws {
        var one = ChatMessage(isUser: true, text: "same words")
        one.attachments = [MessageAttachment(kind: .file, name: "one.pdf", path: "/a/one.pdf",
                                            content: nil, tokens: nil, isPaste: false)]
        var two = ChatMessage(isUser: true, text: "same words")
        two.serverID = "s3"
        two.attachments = [MessageAttachment(kind: .file, name: "two.pdf", path: "/b/two.pdf",
                                            content: nil, tokens: nil, isPaste: false)]

        let merged = ConversationMerge.merge(current: [one], incoming: [two], streamingID: nil)
        #expect(merged.count == 2)
        #expect(merged[0].id == one.id)
        #expect(merged[1].id == two.id)
        #expect(try #require(merged[0].attachments.first).path == "/a/one.pdf")
        #expect(try #require(merged[1].attachments.first).path == "/b/two.pdf")
    }
}

@Suite("Resume refusals")
struct ResumeRefusalTests {
    @Test("Not-found and busy refusals are retried for a short window; only then is the chat given up")
    func window() {
        #expect(ResumeRefusal.verdict(code: 4007, misses: 0) == .retry)
        #expect(ResumeRefusal.verdict(code: 4007, misses: 1) == .retry)
        #expect(ResumeRefusal.verdict(code: 4007, misses: 2) == .giveUp)
        #expect(ResumeRefusal.verdict(code: 4001, misses: 2) == .giveUp)
        #expect(ResumeRefusal.verdict(code: 4009, misses: 9) == .retry)   // busy never forgets the chat
        #expect(ResumeRefusal.verdict(code: 5000, misses: 0) == .notARefusal)
    }
}

@Suite("History window")
struct HistoryWindowTests {
    @Test("Only the latest rows are drawn, and nothing is dropped")
    func latestOnly() {
        let all = Array(0..<200)
        let shown = HistoryWindow.visible(all, limit: HistoryWindow.initial)
        #expect(shown.count == 60); #expect(shown.last == 199); #expect(shown.first == 140)
        #expect(HistoryWindow.hidden(total: 200, limit: 60) == 140)
        #expect(HistoryWindow.visible([1, 2], limit: 60).count == 2)
    }

    @Test("Revealing grows by a step and stops at what exists")
    func grows() {
        #expect(HistoryWindow.grown(limit: 60, total: 200) == 100)
        #expect(HistoryWindow.grown(limit: 180, total: 200) == 200)
        #expect(HistoryWindow.grown(limit: 200, total: 200) == 200)
        #expect(HistoryWindow.hidden(total: 200, limit: 200) == 0)
    }

    @Test("A message that must be shown widens the window to include itself")
    func covering() {
        #expect(HistoryWindow.limit(covering: 10, total: 200, current: 60) == 190)
        #expect(HistoryWindow.limit(covering: 190, total: 200, current: 60) == 60)
    }

    @Test("Window shifts of the same conversation keep marker and run decisions")
    func groupingStable() {
        var msgs: [ChatMessage] = []
        for i in 0..<30 { var m = ChatMessage(isUser: i % 3 == 0, text: "m\(i)"); m.sentAt = Date(timeIntervalSince1970: Double(i) * 1800); msgs.append(m) }
        let full = ConversationLayout.items(for: msgs)
        let tail = Array(HistoryWindow.visible(full, limit: 10))
        for item in tail { #expect(full.first { $0.id == item.id } == item) }
        // Computed on the slice alone, the first row would invent a marker the whole does not have.
        let sliceOnly = ConversationLayout.items(for: Array(msgs.suffix(10)))
        #expect(sliceOnly.first?.marker != nil)
        #expect(tail.first?.marker == full.first { $0.id == tail.first?.id }?.marker)
    }

    @Test("The anchor puts the same row back where it was, or admits it cannot")
    func anchor() {
        // Row 100 pt tall, top 200 below the viewport top, viewport 800.
        let f = HistoryWindow.anchor(rowTop: 200, rowHeight: 100, viewport: 800)!
        // Row point at fraction f and viewport point at fraction f meet: top lands at f*(H-h).
        #expect(abs(f * (800 - 100) - 200) < 0.001)
        #expect(HistoryWindow.anchor(rowTop: -20, rowHeight: 100, viewport: 800) == nil)
        #expect(HistoryWindow.anchor(rowTop: 10, rowHeight: 900, viewport: 800) == nil)
    }
}

@MainActor
@Suite("Live status narration")
struct LiveStatusTests {
    private func tool(_ name: String, _ args: [String: String] = [:], context: String? = nil, label: String? = nil, progress: String? = nil, id: String = "t") -> LiveTool {
        LiveTool(id: id, name: name, args: args, context: context, hostLabel: label, progress: progress)
    }
    private func line(_ tools: [LiveTool] = [], subs: Int = 0, base: LiveStatus.Base = .none, stopping: Bool = false, active: Bool = true) -> String? {
        LiveStatus.line(tools: tools, subagents: subs, base: base, stopping: stopping, turnActive: active)
    }

    @Test("The host's own words come first: progress, then its tool label")
    func hostWords() {
        #expect(line([tool("tool_call", label: "Gmail · Search mail")]) == "Gmail · Search mail")
        #expect(line([tool("mcp__x__y", label: "Gmail · Search mail", progress: "Indexing 40 of 90")]) == "Indexing 40 of 90")
    }

    @Test("Arguments name the object when the host gave no label")
    func objects() {
        #expect(line([tool("read_file", ["path": "/a/b/notes.md"])]) == "Reading notes.md")
        #expect(line([tool("web_search", ["query": "dutch tax"])]) == "Looking up dutch tax")
        #expect(line([tool("grep", ["pattern": "TODO"])]) == "Searching TODO")
        #expect(line([tool("web_extract", ["url": "https://example.nl/x"])]) == "Looking up example.nl")
        #expect(line([tool("skill_view", ["name": "obsidian"])]) == "Loading skill obsidian")
        #expect(line([tool("patch", ["path": "x/Chat.swift"])]) == "Editing Chat.swift")
        #expect(line([tool("mcp__icloud__list_events", context: "next week")]) == "Checking iCloud calendar")
    }

    @Test("A command's text is never read out")
    func commandHidden() {
        #expect(line([tool("terminal", ["command": "rm -rf secret"])]) == "Running a command")
        #expect(line([tool("execute_code")]) == "Running a command")
    }

    @Test("Unknown tools get a readable name, never a raw identifier")
    func unknown() {
        #expect(line([tool("mcp__homekit__set_scene")]) == "Using set scene")
        #expect(line([tool("")]) == "Working")
        #expect(line([tool("tool_call")]) == "Using a connected app")
    }

    @Test("Concurrent tools show the newest and count the rest")
    func concurrent() {
        let tools = [tool("read_file", ["path": "a.md"], id: "1"), tool("web_search", ["query": "q"], id: "2"), tool("read_file", ["path": "c.md"], id: "3")]
        #expect(line(tools) == "Reading c.md +2")
    }

    @Test("Nothing runs past the width")
    func width() {
        let long = line([tool("web_search", ["query": String(repeating: "word ", count: 30)], id: "1"), tool("read_file", ["path": "n.md"], id: "2")])!
        #expect(long.count <= LiveStatus.limit)
        let one = line([tool("web_search", ["query": String(repeating: "abcdefgh ", count: 20)])])!
        #expect(one.count <= LiveStatus.limit); #expect(!one.hasSuffix(" …"))
    }

    @Test("Order of importance: stopping, tools, children, then the model")
    func priority() {
        #expect(line([tool("read_file")], stopping: true) == "Stopping")
        #expect(line([tool("read_file", ["path": "a.md"])], subs: 3) == "Reading a.md")
        #expect(line(subs: 2) == "2 subagents working")
        #expect(line(subs: 1, active: false) == "1 subagent working")
        #expect(line(base: .writing) == "is responding")
        #expect(line(base: .thinking) == "Thinking")
    }

    @Test("When nothing is going on there is no status, so none can go stale")
    func idle() {
        #expect(line(active: false) == nil)
        #expect(line(base: .writing, active: false) == nil)
    }

    @Test("A5: the pill's working indicator follows the derived presence state only")
    @MainActor func workingIndicator() {
        let presence = PresenceStore()
        presence.activities.removeAll()
        // Not set up, then idle once attached: no indicator.
        #expect(!presence.showsWorkingIndicator)
        presence.applyServer(configured: true, state: .connected)
        presence.chatAttached = true
        #expect(!presence.showsWorkingIndicator)
        // A run in flight: indicator on, whatever the line says —
        // generic thinking and a plan phase alike.
        presence.liveStep = "Thinking"
        #expect(presence.showsWorkingIndicator)
        presence.liveStep = "Audit the code"
        #expect(presence.showsWorkingIndicator)
        // Waiting on him outranks working: the indicator goes off
        // even though the run is still in flight underneath.
        let question = PendingRequest(kind: .clarify, envelopeID: "q", requestID: "q", questions: [.init(id: "single", text: "Which?", choices: ["A"])])
        presence.openRequests = [OpenRequest(messageID: UUID(), request: question, text: "Which?")]
        #expect(!presence.showsWorkingIndicator)
        // Clearing the request restores it; ending the run clears it.
        presence.openRequests = []
        #expect(presence.showsWorkingIndicator)
        presence.liveStep = nil
        #expect(!presence.showsWorkingIndicator)
    }

    @Test("Host tool.start payloads are read for labels, preview and arguments")
    func payload() {
        let t = HermesChat.liveTool(id: "i", name: "tool_call", payload: [
            "args": ["name": "gmail_search", "n": 3], "context": "from Sam",
            "labels": [["app": "Gmail", "action": "Search", "emoji": "🔗"]],
        ])
        #expect(t.hostLabel == "Gmail · Search"); #expect(t.context == "from Sam"); #expect(t.args == ["name": "gmail_search"])
    }
}

@Suite("Calm activity narration")
struct CalmNarrationTests {
    private func tool(_ name: String, _ args: [String: String] = [:], label: String? = nil) -> LiveTool {
        LiveTool(id: "t", name: name, args: args, context: nil, hostLabel: label, progress: nil)
    }

    @Test("A connected app's mechanical name is said as what it does")
    func connectedApps() {
        #expect(LiveStatus.phrase(for: tool("mcp__icloud_cal__calendar_list_events")) == "Checking iCloud calendar")
        #expect(LiveStatus.phrase(for: tool("tool_call", ["name": "mcp__icloud_ro__mail_search_messages"])) == "Searching iCloud mail")
        #expect(LiveStatus.phrase(for: tool("mcp__whatsapp__send_message")) == "Sending WhatsApp messages")
    }

    @Test("A host label of the 'app · action' shape is rewritten, other labels are left alone")
    func mechanicalLabels() {
        #expect(LiveStatus.naturalLabel("iCloud · list") == "Checking iCloud")
        #expect(LiveStatus.naturalLabel("list · iCloud") == "Checking iCloud")
        #expect(LiveStatus.naturalLabel("Gmail · Search mail") == "Gmail · Search mail")
        #expect(LiveStatus.phrase(for: tool("something_odd", label: "iCloud · list")) == "Checking iCloud")
    }

    @Test("A generic Thinking waits for its breath; a specific line replaces a generic one at once")
    func breathBetweenTools() {
        var h = StatusHold(); let t0 = Date()
        #expect(h.offer("Reading a.md", now: t0) == .show)
        // The generic line is a breath, not news: it waits its settle time.
        guard case .wait(let left) = h.offer("Thinking", now: t0.addingTimeInterval(0.1)) else {
            Issue.record("expected the generic line to wait")
            return
        }
        #expect(abs(left - (StatusHold.genericSettle - 0.1)) < 0.02)
        #expect(h.shown == "Reading a.md")
        guard case .wait = h.offer("Searching x", now: t0.addingTimeInterval(0.2)) else {
            Issue.record("a burst must not replace the current step"); return
        }
        #expect(h.shown == "Reading a.md")
        #expect(h.offer("Searching x", now: t0.addingTimeInterval(1.7)) == .show)
        #expect(h.shown == "Searching x")
        guard case .wait = h.offer("Thinking", now: t0.addingTimeInterval(4)) else {
            Issue.record("a brief gap after a long call should not flash Thinking"); return
        }
        #expect(h.offer("Thinking", now: t0.addingTimeInterval(4.6)) == .show)
    }

    @Test func compactStatusUsesOperationAndObjectiveEvidence() {
        #expect(LiveStatus.objective("Phase 2: Review recent implementation changes and test coverage") == "Reviewing tests")
        #expect(LiveStatus.objective("Phase 3: arbitrary prose that is not safe to echo") == "Following plan")
        #expect(LiveStatus.compactOperation("Phase 2 reviewing") == nil)
        #expect(LiveStatus.compactOperation("Reading GOAL.md") == "Reading GOAL.md")
        #expect(LiveStatus.compactTool(tool("todo_list")) == "Recording todo list")
        #expect(LiveStatus.compactTool(tool("terminal", ["command": "sleep 15"])) == "Waiting 15 seconds")
        #expect(LiveStatus.shellPhrase("sleep 15 && echo 'done waiting'") == "Waiting 15 seconds")
        #expect(LiveStatus.shellPhrase("sleep 15 && cat GOAL.md") != "Waiting 15 seconds")
        #expect(ActivityWork.operation(name: "tool_call", args: ["calls": [["name": "todo_list"]]]).label == "Recording todo list")
        let mixed = ActivityWork.operation(name: "tool_call", args: ["calls": [["name": "todo_list"], ["name": "read_file"]]])
        #expect(mixed.label != "Recording todo list")
        let duplicate = ProfileStep(title: "Waited 15 seconds", detail: "Waited 15 seconds", state: .done)
        #expect(ActivityDetail.timelineDetail(duplicate) == nil)
        let failed = ProfileStep(title: "Exit check failed", detail: "Command failed (exit code 1)", state: .failed)
        #expect(ActivityDetail.timelineDetail(failed) == failed.detail)
        #expect(LiveStatus.shellPhrase("find . -name '*.swift' | wc -l") == "Counting Swift files")
        #expect(LiveStatus.shellPhrase("printf '%s' '*.swift' | wc -l") == "Counting lines")
        #expect(LiveStatus.shellPhrase("echo 'sleep 15'") != "Waiting 15 seconds")
    }
}

@Suite("Each conversation has its own activity")
@MainActor
struct ConversationIsolationTests {
    @Test("Live work of another chat is not shown; finished work of every chat is")
    func liveWorkStaysInItsChat() {
        let presence = PresenceStore()
        presence.activities.removeAll()
        let a = presence.log(.chat, title: "A", summary: "Thinking", complete: false, liveLabel: "Reading a.md")
        presence.update(a) {
            $0.conversation = "chat-a"
            $0.steps = [ProfileStep(toolID: "a1", title: "Read a.md", detail: "Read the notes", state: .current)]
        }
        let b = presence.log(.chat, title: "B", summary: "Thinking", complete: false, liveLabel: "Searching")
        presence.update(b) {
            $0.conversation = "chat-b"
            $0.steps = [ProfileStep(toolID: "b1", title: "Searched the mail", detail: "Searched the mail", state: .done)]
        }
        let done = presence.log(.chat, title: "Old", summary: "2 steps", complete: true)
        presence.update(done) {
            $0.conversation = "chat-a"
            $0.steps = [ProfileStep(toolID: "o1", title: "Checked the diary", detail: "Checked the diary", state: .done)]
        }
        presence.shownConversation = "chat-b"
        let titles = Set(presence.visibleActivities.map(\.title))
        #expect(titles == ["B", "Old"])
        presence.shownConversation = "chat-a"
        #expect(Set(presence.visibleActivities.map(\.title)) == ["A", "Old"])
    }

    @Test("The avatar keeps working between two turns of one piece of work, and idles once the host says so")
    func workingAcrossTheGap() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "web_search", "tool_id": "a"]])
        h.chat.handleEvent(["type": "tool.complete", "payload": ["tool_id": "a"]])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "completed", "text": "ok"]])
        // The record is closed, the avatar is still working: a follow-up may come.
        #expect(h.presence.activities.first?.complete == true)
        #expect(h.presence.liveStep != nil)
        h.chat.handleEvent(["type": "message.start"])
        #expect(h.presence.liveStep != nil)
        h.chat.handleEvent(["type": "session.info", "payload": ["running": false]])
        #expect(h.presence.liveStep == nil)
    }

    @Test("A session.info that does not say whether the session runs changes nothing")
    func silentInfoIsNotAnEnd() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "tool.start", "payload": ["name": "web_search", "tool_id": "a"]])
        h.chat.handleEvent(["type": "session.info", "payload": ["model": "x", "cwd": "/tmp"]])
        #expect(h.presence.liveStep != nil)
        #expect(h.presence.activities.first?.complete == false)
    }

    @Test("A failed turn ends the work at once")
    func failureIsImmediate() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start"])
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "failed"]])
        #expect(h.presence.activities.first?.complete == true)
        #expect(h.presence.activities.first?.detailStatusColor != .green)
        #expect(h.presence.liveStep == nil)
    }
}

@Suite("Sidebar titles and chat actions")
@MainActor
struct SidebarAndActionsTests {
    private func settle(_ h: ChatHarness, until done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("Title weight: regular idle, semibold running, bold unread, unread wins")
    func weights() {
        #expect(SidePanel.weight(running: false, unread: false) == .regular)
        #expect(SidePanel.weight(running: true, unread: false) == .semibold)
        #expect(SidePanel.weight(running: false, unread: true) == .bold)
        #expect(SidePanel.weight(running: true, unread: true) == .bold)
    }

    @Test("The requests match the routes the installed host answers")
    func requestShape() {
        let del = HermesChat.mutationRequest(operation: "delete", key: "k", profile: "p", revision: 3, generation: 2, requestID: "r")
        #expect(del.method == "DELETE")
        let names = Dictionary(uniqueKeysWithValues: del.query.map { ($0.name, $0.value ?? "") })
        #expect(names == ["profile": "p", "request_id": "r", "expected_revision": "3", "expected_generation": "2"])
        let arch = HermesChat.mutationRequest(operation: "archive", key: "k", profile: "p", revision: 3, generation: 2, requestID: "r")
        let body = arch.json as? [String: Any]
        #expect(arch.method == "PATCH")
        #expect(body?["archived"] as? Bool == true)
        #expect(body?["profile"] as? String == "p")
        #expect(body?["expected_generation"] as? Int == 2)
    }

    @Test("Confirmed archive and delete remove the row; pending clears")
    func confirmed() async {
        let h = ChatHarness()
        var asked: [String] = []
        h.chat.mutationOverride = { key, op in asked.append(op + ":" + key); return .done }
        h.chat.archiveSession("side-1")
        #expect(h.chat.pendingSessions.contains("side-1"))
        await settle(h) { h.chat.pendingSessions.isEmpty }
        h.chat.deleteSession("side-2")
        await settle(h) { h.chat.pendingSessions.isEmpty }
        #expect(asked == ["archive:side-1", "delete:side-2"])
        #expect(h.chat.sessionNotice == nil)
    }

    @Test("A refusal is said, and the saved copy and row are kept")
    func refusal() async {
        let h = ChatHarness()
        h.chat.mutationOverride = { _, _ in .refused(HermesChat.refusalText(status: 409, detail: "session_busy")) }
        h.chat.deleteSession("side-3")
        await settle(h) { h.chat.sessionNotice != nil }
        #expect(h.chat.sessionNotice?.contains("Could not delete") == true)
        #expect(h.chat.sessionNotice?.contains("still replying") == true)
        #expect(h.chat.pendingSessions.isEmpty)
    }

    @Test("Already gone counts as deleted")
    func absent() async {
        let h = ChatHarness()
        h.chat.mutationOverride = { _, _ in .absent }
        h.chat.deleteSession("side-4")
        await settle(h) { h.chat.pendingSessions.isEmpty }
        #expect(h.chat.sessionNotice == nil)
    }
}

@Suite("Attachments, build info and the question card")
@MainActor
struct AttachmentTests {
    private let paste = "@file:.hermes/composer-pastes/pasted_content_2026-12-11_08-59-35-684_5b490d.txt\n\n--- Attached Context ---\n\n📄 @file:.hermes/composer-pastes/pasted_content_2026-12-11_08-59-35-684_5b490d.txt (920 tokens)\n```\nline one\n```swift\ninner\n```\nlast line\n```"

    @Test("A long paste becomes one card holding the whole text, fences inside included")
    func pasteCard() {
        let split = MessageAttachment.split(paste)
        #expect(split.text.isEmpty)
        #expect(split.attachments.count == 1)
        let card = split.attachments[0]
        #expect(card.isPaste && card.title == "Pasted content" && card.tokens == 920)
        #expect(card.content == "line one\n```swift\ninner\n```\nlast line")
        #expect(card.detail.contains("B") && card.detail.contains("920 tokens"))
    }

    @Test("Typed words stay a bubble beside the card; plain text is untouched")
    func typedAndPlain() {
        let withWords = MessageAttachment.split("Summarize this\n\n" + paste)
        #expect(withWords.text == "Summarize this" && withWords.attachments.count == 1)
        #expect(MessageAttachment.split("Just a message with an email a@example.org").attachments.isEmpty)
        #expect(MessageAttachment.split("Just text").text == "Just text")
    }

    @Test("A named file and an image note each get a card; an image has no viewer content")
    func fileAndImage() {
        let split = MessageAttachment.split("Look\n\n@file:/tmp/notes/plan.md\n\n[The user attached an image: shot.png]\n[Examine it with the vision_analyze tool using image_url: /tmp/shot.png]")
        #expect(split.text == "Look")
        #expect(split.attachments.map(\.name) == ["plan.md", "shot.png"])
        #expect(split.attachments[0].rendersMarkdown && split.attachments[1].kind == .image)
        #expect(split.attachments.allSatisfy { $0.content == nil })
    }

    @Test("A file path with spaces keeps its content and token count")
    func spacedPath() throws {
        let raw = "@file:/uploads/my report.pdf\n\n--- Attached Context ---\n📄 @file:/uploads/my report.pdf (12 tokens)\n```\nhello world\n```"
        let split = MessageAttachment.split(raw)
        #expect(split.text.isEmpty)
        #expect(split.attachments.count == 1)
        let attachment = try #require(split.attachments.first)
        #expect(attachment.path == "/uploads/my report.pdf")
        #expect(attachment.content == "hello world")
        #expect(attachment.tokens == 12)
    }

    @Test("A bare image marker takes the path from the following vision line")
    func bareImageMarker() {
        let raw = "[image]\n[Examine it with the vision_analyze tool using image_url: /tmp/a.png]\n\nWhat is this?"
        let split = MessageAttachment.split(raw)
        #expect(split.attachments.count == 1)
        #expect(split.attachments[0].kind == .image)
        #expect(split.attachments[0].path == "/tmp/a.png")
        #expect(split.text == "What is this?")
    }

    @Test("An inline picture is one image, not chat text or a filesystem path")
    func inlineImage() {
        let raw = "look\n\ndata:image/png;base64,iVBORw0KGgo=\n\ndone"
        let split = MessageAttachment.split(raw)
        #expect(split.attachments.count == 1)
        #expect(split.attachments[0].kind == .image)
        #expect(split.attachments[0].path.isEmpty)
        #expect(split.attachments[0].inlineData != nil)
        #expect(split.text == "look\n\ndone")
    }

    @Test("Warnings without attachments stay in the transcript")
    func warningsStay() {
        let raw = "hello\n\n--- Context Warnings ---\nSome warning"
        let split = MessageAttachment.split(raw)
        #expect(split.attachments.isEmpty)
        #expect(split.text == raw)
    }

    @Test("A pasted-only message from history keeps its row and survives the cache")
    func historyAndCache() throws {
        let message = HermesChat.chatMessage(from: ["role": "user", "content": paste, "messageId": "m1"])
        #expect(message?.attachments.count == 1 && message?.text == "")
        let data = try JSONEncoder().encode(try #require(message))
        let back = try JSONDecoder().decode(ChatMessage.self, from: data)
        #expect(back.attachments == message?.attachments)
    }

    @Test("Build info names version, build, commit and time")
    func buildInfo() {
        let line = BuildInfo.summary(["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "7",
                                      "HermesGitCommit": "abc1234+changes", "HermesBuildTimestamp": "2026-12-11T09:10:24Z"],
                                     locale: Locale(identifier: "en_US_POSIX"))
        #expect(line.hasPrefix("Hermes v0.1.0 (7)\nCommit abc1234+changes · built 11 Dec 2026"))
        #expect(BuildInfo.summary([:]).contains("unknown"))
    }

    @Test("A question says it waits for an answer, not for an OK")
    func statusWording() {
        let presence = PresenceStore()
        let question = PendingRequest(kind: .clarify, envelopeID: "q", requestID: "q", questions: [.init(id: "single", text: "Which?", choices: ["A"])])
        presence.openRequests = [OpenRequest(messageID: UUID(), request: question, text: "Which?")]
        presence.liveStep = nil
        #expect(presence.statusLine == "waiting for your answer")
    }

    @Test("A line that only ran long is asked again shorter; other failures are not")
    func tooLong() {
        #expect(ActivityNarrator.tooLong("Running UI test suite regression checks"))
        #expect(!ActivityNarrator.tooLong("Reviewing calendar events"))
        #expect(!ActivityNarrator.tooLong("The suite passed and everything works fine today ok"))
    }
}

@Suite("Questions and requests from the host")
@MainActor
struct HostPromptTests {
    @Test("A viewer's question becomes the request frame the card is built from")
    func clarifyEnvelope() {
        let prompt: [String: Any] = ["kind": "clarify", "prompt_id": "p1", "execution_generation": 4,
                                     "question": "Which one?", "choices": ["A", "B (recommended)"], "multi_select": false]
        let frame = HermesChat.promptEnvelope(prompt, sessionID: "s1")
        let params = frame?["params"] as? [String: Any]
        #expect(frame?["id"] as? String == "p1")
        #expect(frame?["method"] as? String == "clarify")
        #expect(params?["question"] as? String == "Which one?")
        #expect(params?["execution_generation"] as? Int == 4)
        #expect(params?["session_id"] as? String == "s1")
        #expect(params?["kind"] == nil && params?["prompt_id"] == nil)
    }

    @Test("An approval keeps the host's id as its request id; unknown kinds and fences are refused")
    func approvalEnvelope() {
        let approval: [String: Any] = ["kind": "approval", "prompt_id": "a1", "execution_generation": 1, "command": "ls", "choices": ["once", "deny"]]
        let params = HermesChat.promptEnvelope(approval, sessionID: "s")?["params"] as? [String: Any]
        #expect(params?["request_id"] as? String == "a1")
        #expect(HermesChat.promptEnvelope(["kind": "sudo", "prompt_id": "x", "execution_generation": 1], sessionID: "s") == nil)
        #expect(HermesChat.promptEnvelope(["kind": "clarify", "prompt_id": "x"], sessionID: "s") == nil)
        #expect(HermesChat.promptEnvelope(["kind": "clarify", "prompt_id": "", "execution_generation": 1], sessionID: "s") == nil)
    }
}

@Suite("New chats in the sidebar")
@MainActor
struct SidebarProvisionalTests {
    private func row(_ id: String, _ title: String, age: TimeInterval = 0) -> HermesSessionRow {
        HermesSessionRow(id: id, title: title, source: "gui", messageCount: 1,
                         lastActive: Date().addingTimeInterval(-age), isActive: false, pinned: false)
    }

    @Test("A chat the host does not list yet stays on top; the host's row replaces it once listed")
    func stays() {
        var provisional = ["new": row("new", "Hello")]
        let first = HermesChat.merged(host: [row("old", "Old", age: 500)], provisional: &provisional, now: Date())
        #expect(first.map(\.id) == ["new", "old"])
        let second = HermesChat.merged(host: [row("new", "Hello there"), row("old", "Old", age: 500)], provisional: &provisional, now: Date())
        #expect(second.map(\.id) == ["new", "old"])
        #expect(second.first?.title == "Hello there")
        #expect(provisional.isEmpty)
    }

    @Test("A provisional row the host never lists is dropped after two minutes")
    func expires() {
        var provisional = ["ghost": row("ghost", "Gone", age: 300)]
        #expect(HermesChat.merged(host: [], provisional: &provisional, now: Date()).isEmpty)
    }
}

@Suite("Work started on another client")
@MainActor
struct CrossClientTests {
    @Test("A running turn is read from the top of the resume reply, not only from info")
    func runningFlag() {
        #expect(HermesChat.hostSaysRunning(["running": true, "info": [:]]))
        #expect(HermesChat.hostSaysRunning(["status": "streaming"]))
        #expect(HermesChat.hostSaysRunning(["info": ["running": true]]))
        #expect(!HermesChat.hostSaysRunning(["running": false, "info": ["running": true]]))
        #expect(!HermesChat.hostSaysRunning([:]))
    }

    @Test("Calls at the tail with no answer yet are the work in progress")
    func unanswered() {
        let rows: [[String: Any]] = [
            ["role": "user", "content": "go"],
            ["role": "assistant", "content": "", "tool_calls": [
                ["id": "a", "function": ["name": "read_file", "arguments": "{\"path\":\"/x/A.swift\"}"]],
                ["id": "b", "function": ["name": "terminal", "arguments": "{\"command\":\"ls\"}"]]]],
            ["role": "tool", "tool_call_id": "a", "content": "ok"],
        ]
        let tools = HermesChat.unansweredTools(in: rows)
        #expect(tools.map(\.id) == ["b"])
        #expect(HermesChat.unansweredTools(in: rows + [["role": "tool", "tool_call_id": "b", "content": "x"]]).isEmpty)
        #expect(HermesChat.unansweredTools(in: rows + [["role": "user", "content": "next"]]).isEmpty)
        #expect(HermesChat.unansweredTools(in: [["role": "assistant", "content": "plain"]]).isEmpty)
    }
}

@Suite("Activity narration lifecycle")
@MainActor
struct NarrationLifecycleTests {
    final class FakeWriter: ActivityWriter, @unchecked Sendable {
        var reply: String?
        var delay: Duration = .zero
        private(set) var briefs: [ActivityBrief] = []
        init(_ reply: String?) { self.reply = reply }
        func write(_ brief: ActivityBrief) async -> String? {
            briefs.append(brief)
            try? await Task.sleep(for: delay)
            return reply
        }
    }

    private func brief(_ steps: [String], goal: String? = nil) -> ActivityBrief {
        ActivityBrief(goal: goal, steps: steps, request: nil)
    }
    private func pause() async { try? await Task.sleep(for: .milliseconds(300)) }
    private func narrator(_ w: FakeWriter?) -> ActivityNarrator {
        ActivityNarrator(writer: w, minimumGap: 0, settle: .milliseconds(1))
    }

    @Test("Secrets, addresses, paths and long opaque strings never reach the model")
    func sanitizing() {
        #expect(ActivityText.sanitize("use token abc123") == nil)
        #expect(ActivityText.sanitize("email me at sam@example.com about it") == "email me at about it")
        #expect(ActivityText.sanitize("open https://example.com/a?key=1 now") == "open example.com now")
        #expect(ActivityText.sanitize("edit /Users/sam/Developer/Chat.swift") == "edit Chat.swift")
        #expect(ActivityText.sanitize("load a1b2c3d4e5f6a7b8c9d0e1f2a3b4 please") == "load please")
    }

    @Test("Only a present-tense line that claims no outcome and fits is accepted")
    func acceptance() {
        #expect(ActivityText.accept("Checking your calendar") == "Checking your calendar")
        #expect(ActivityText.accept("\"Reviewing the sidebar code.\"") == "Reviewing the sidebar code")
        #expect(ActivityText.accept("Finished fixing the bug") == nil)
        #expect(ActivityText.accept("Fixing it successfully") == nil)
        #expect(ActivityText.accept("The calendar is ready") == nil)
        #expect(ActivityText.accept("Checking everything in the whole repository twice") == nil)
        #expect(ActivityText.accept("Opening /etc/hosts") == nil)
        #expect(ActivityText.accept(nil) == nil)
    }

    @Test("An in-progress task becomes a status line, or nothing")
    func taskLines() {
        #expect(ActivityText.line(fromTask: "Fix the sidebar delete") == "Fixing the sidebar delete")
        #expect(ActivityText.line(fromTask: "Updating the tests") == "Updating the tests")
        #expect(ActivityText.line(fromTask: "Sidebar delete") == nil)
        // A credential word is context; a credential value is not.
        #expect(ActivityText.line(fromTask: "Fix the token handling") == "Fixing the token handling")
        #expect(ActivityText.line(fromTask: "Fix the api_key=abc123def handling") == nil)
    }

    @Test("It asks once the work has grown into something, not for every event")
    func askingRarely() async {
        let w = FakeWriter("Reviewing the composer code")
        let n = narrator(w)
        n.begin(conversation: "c1", turn: "t1")
        n.note(brief(["Reading A.swift"]), newOperation: true)
        n.note(brief(["Reading A.swift", "Reading B.swift"]), newOperation: true)
        await pause()
        #expect(w.briefs.count == 1)
        #expect(n.text(conversation: "c1", turn: "t1") == "Reviewing the composer code")
        // More of the same kind of work is the same purpose.
        for _ in 0..<4 { n.note(brief(["Reading A.swift", "Reading B.swift"]), newOperation: true) }
        await pause()
        #expect(w.briefs.count == 1)
    }

    @Test("A new task asks again; a changed kind of work after enough steps does too")
    func purposeChange() async {
        let w = FakeWriter("Fixing the sidebar")
        let n = narrator(w)
        n.begin(conversation: "c1", turn: "t1")
        n.note(brief(["Reading A.swift"], goal: "Fix the sidebar"), newOperation: false)
        await pause()
        #expect(w.briefs.count == 1)
        n.note(brief(["Reading A.swift"], goal: "Fix the sidebar"), newOperation: false)
        await pause()
        #expect(w.briefs.count == 1)
        n.note(brief(["Reading A.swift"], goal: "Run the tests"), newOperation: false)
        await pause()
        #expect(w.briefs.count == 2)
    }

    @Test("Nothing is shown for another conversation or turn, and a new turn clears it")
    func isolation() async {
        let w = FakeWriter("Checking your calendar")
        let n = narrator(w)
        n.begin(conversation: "c1", turn: "t1")
        n.note(brief(["a", "b", "c"]), newOperation: true); n.note(brief(["a", "b", "c"]), newOperation: true)
        await pause()
        #expect(n.text(conversation: "c1", turn: "t1") != nil)
        #expect(n.text(conversation: "c2", turn: "t1") == nil)
        #expect(n.text(conversation: "c1", turn: "t2") == nil)
        n.begin(conversation: "c1", turn: "t2")
        #expect(n.current == nil)
    }

    @Test("An answer that arrives after the turn or chat changed is dropped")
    func staleAnswer() async {
        let w = FakeWriter("Checking your calendar")
        w.delay = .milliseconds(60)
        let n = narrator(w)
        n.begin(conversation: "c1", turn: "t1")
        n.note(brief(["a", "b"]), newOperation: true); n.note(brief(["a", "b"]), newOperation: true)
        try? await Task.sleep(for: .milliseconds(20))
        n.begin(conversation: "c2", turn: "t9")
        try? await Task.sleep(for: .milliseconds(150))
        #expect(n.current == nil)
    }

    @Test("A reply that claims an outcome is never shown; no model means no calls")
    func neverInventsOutcomes() async {
        let w = FakeWriter("Finished fixing the bug")
        let n = narrator(w)
        n.begin(conversation: "c1", turn: "t1")
        n.note(brief(["a", "b"]), newOperation: true); n.note(brief(["a", "b"]), newOperation: true)
        await pause()
        #expect(n.current == nil)
        let none = narrator(nil)
        none.begin(conversation: "c1", turn: "t1")
        none.note(brief(["a", "b", "c"]), newOperation: true)
        await pause()
        #expect(none.current == nil)
    }

    @Test("The line holds between operations, yields to the host's words and to Stop")
    func lineOrder() {
        let tool = LiveTool(id: "1", name: "read_file", args: ["path": "/x/Chat.swift"])
        #expect(LiveStatus.line(tools: [], subagents: 0, base: .thinking, stopping: false, turnActive: true,
                                summary: "Reviewing the composer") == "Reviewing the composer")
        #expect(LiveStatus.line(tools: [tool], subagents: 0, base: .none, stopping: false, turnActive: true,
                                summary: "Reviewing the composer") == "Reading Chat.swift")
        var hosted = tool; hosted.progress = "Indexing the project"
        #expect(LiveStatus.line(tools: [hosted], subagents: 0, base: .none, stopping: false, turnActive: true,
                                summary: "Reviewing the composer") == "Indexing the project")
        #expect(LiveStatus.line(tools: [tool], subagents: 0, base: .none, stopping: true, turnActive: true,
                                summary: "Reviewing the composer") == "Stopping")
        #expect(LiveStatus.line(tools: [], subagents: 0, base: .none, stopping: false, turnActive: false,
                                summary: "Reviewing the composer") == nil)
        #expect(LiveStatus.line(tools: [tool], subagents: 0, base: .none, stopping: false, turnActive: true) == "Reading Chat.swift")
    }
}

@Suite("Status hold")
struct StatusHoldTests {
    @Test("The first line shows at once; specific lines stay readable; a generic one waits its breath")
    func dwell() {
        var h = StatusHold(); let t0 = Date()
        #expect(h.offer("Thinking", now: t0) == .show)
        #expect(h.offer("Reading a.md", now: t0.addingTimeInterval(0.2)) == .show)
        #expect(h.shown == "Reading a.md")
        guard case .wait(let left) = h.offer("Thinking", now: t0.addingTimeInterval(0.3)) else {
            Issue.record("expected the generic line to wait")
            return
        }
        #expect(abs(left - (StatusHold.genericSettle - 0.1)) < 0.02)
        guard case .wait = h.offer("Searching x", now: t0.addingTimeInterval(0.35)) else {
            Issue.record("a burst must not replace the current step"); return
        }
        #expect(h.shown == "Reading a.md")
        #expect(h.offer("Searching x", now: t0.addingTimeInterval(1.7)) == .show)
        #expect(h.shown == "Searching x")
    }

    @Test("Urgent lines are never held behind a dwell")
    func urgentIsImmediate() {
        var h = StatusHold(); let t0 = Date()
        #expect(h.offer("Reading a.md", now: t0) == .show)
        #expect(h.offer("Waiting for your answer", now: t0.addingTimeInterval(0.1)) == .show)
        #expect(h.shown == "Waiting for your answer")
        #expect(h.offer("Reading a.md", now: t0.addingTimeInterval(0.2)) == .show)
        #expect(h.offer("Stopping", now: t0.addingTimeInterval(0.3)) == .show)
        #expect(h.shown == "Stopping")
    }

    @Test("The same line changes nothing; clearing is never held")
    func sameAndClear() {
        var h = StatusHold(); let t0 = Date()
        _ = h.offer("Writing", now: t0)
        #expect(h.offer("Writing", now: t0.addingTimeInterval(0.1)) == .unchanged)
        #expect(h.offer(nil, now: t0.addingTimeInterval(0.1)) == .show)
        #expect(h.shown == nil)
        #expect(h.offer(nil, now: t0.addingTimeInterval(0.2)) == .unchanged)
        #expect(h.offer("Thinking", now: t0.addingTimeInterval(0.25)) == .show)
    }
}

import Network

/// A real loopback WebSocket server that answers with one large frame,
/// the way the host answers `session.resume` for a long chat.
private final class LoopbackSocketServer: @unchecked Sendable {
    let listener: NWListener
    private let payload: String
    private(set) var port: UInt16 = 0

    init(frameBytes: Int) throws {
        payload = String(repeating: "x", count: frameBytes)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params, on: .any)
    }

    func start() async throws {
        let text = payload
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            let meta = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "frame", metadata: [meta])
            connection.send(content: text.data(using: .utf8), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var done = false
            listener.stateUpdateHandler = { state in
                guard !done else { return }
                switch state {
                case .ready: done = true; c.resume()
                case .failed(let e): done = true; c.resume(throwing: e)
                default: break
                }
            }
            listener.start(queue: .global())
        }
        port = listener.port?.rawValue ?? 0
    }
}

@MainActor
@Suite("A long chat fits through the socket")
struct GatewayFrameSizeTests {
    private func firstFrameSize(configured: Bool, frameBytes: Int) async throws -> Int? {
        let server = try LoopbackSocketServer(frameBytes: frameBytes)
        try await server.start()
        defer { server.listener.cancel() }
        let url = URL(string: "ws://127.0.0.1:\(server.port)/")!
        let request = URLRequest(url: url)
        let socket = configured ? HermesGateway.makeSocket(request: request, session: URLSession(configuration: .ephemeral))
                                : URLSession(configuration: .ephemeral).webSocketTask(with: request)
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        do {
            if case .string(let text) = try await socket.receive() { return text.utf8.count }
            return nil
        } catch { return nil }
    }

    @Test("The limit is Hermex's 16 MiB, far above URLSession's 1 MiB default")
    func limit() {
        #expect(HermesGateway.maximumFrameBytes == 16 * 1024 * 1024)
        let socket = HermesGateway.makeSocket(request: URLRequest(url: URL(string: "ws://127.0.0.1:1/")!))
        #expect(socket.maximumMessageSize == 16 * 1024 * 1024)
        socket.cancel()
    }

    @Test("Without the limit a 3 MiB reply is refused; with it the reply arrives whole (real loopback socket)")
    func largeReply() async throws {
        let size = 3 * 1024 * 1024
        #expect(try await firstFrameSize(configured: false, frameBytes: size) == nil)
        #expect(try await firstFrameSize(configured: true, frameBytes: size) == size)
    }
}

@MainActor
@Suite("Sample chat never passes for his chat")
struct SampleChatTests {
    @Test("A saved copy holding only the sample's words is that sample and is dropped")
    func contaminatedFile() {
        var real = ChatMessage(isUser: true, text: "my real message"); real.sentAt = nil
        var hosted = ChatMessage(isUser: false, text: ChatMessage.mock[1].text); hosted.serverID = "9"
        let saved = ChatMessage.mock.map { var m = $0; m.isSample = false; return m } + [real, hosted]
        let cleaned = RootView.withoutSample(saved)
        #expect(cleaned.map(\.text) == ["my real message", ChatMessage.mock[1].text])
    }

    @Test("The sample is never merged into a real conversation")
    func mergeDropsSample() {
        var host = ChatMessage(isUser: true, text: "real"); host.serverID = "1"
        let merged = ConversationMerge.merge(current: ChatMessage.mock, incoming: [host], streamingID: nil)
        #expect(merged.map(\.text) == ["real"])
    }

    @Test("The sample is flagged so it is never saved")
    func flagged() { #expect(ChatMessage.mock.allSatisfy { $0.isSample }) }

    @Test("A refused chat list says so in plain words")
    func failureWords() {
        #expect(HermesChat.sessionsFailure(code: 401, data: Data()).contains("sign-in"))
        #expect(HermesChat.sessionsFailure(code: 400, data: Data(#"{"detail":"order must be one of"}"#.utf8)).contains("order must be one of"))
        #expect(HermesChat.sessionsFailure(code: 0, data: Data()).contains("no answer"))
    }
}


// MARK: - Cache-first conversations, background runs, command narration

@MainActor
@Suite("Conversation cache and background runs")
struct ConversationCacheTests {
    private func cache() -> ConversationCache {
        ConversationCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-\(UUID().uuidString)", isDirectory: true))
    }
    private func rows(_ texts: String...) -> [ChatMessage] {
        texts.enumerated().map { ChatMessage(isUser: $0.offset % 2 == 0, text: $0.element) }
    }

    @Test func scopedByServerProfileAndSession() {
        let c = cache()
        let a = ConversationCache.id(server: "s1", profile: "default", session: "k")
        let b = ConversationCache.id(server: "s1", profile: "work", session: "k")
        let d = ConversationCache.id(server: "s2", profile: "default", session: "k")
        c.save(CachedConversation(messages: rows("one"), reading: nil, draft: nil, savedAt: Date()), id: a)
        #expect(c.load(a)?.messages.first?.text == "one")
        #expect(c.load(b) == nil)
        #expect(c.load(d) == nil)
    }

    @Test func identitiesReadingPositionAndDraftSurvive() {
        let c = cache()
        let id = ConversationCache.id(server: "s", profile: "p", session: "k")
        let m = rows("a", "b", "c")
        let r = ReadingPosition(rowID: m[1].id, fraction: 0.25)
        c.save(CachedConversation(messages: m, reading: r, draft: "half a thought", savedAt: Date()), id: id)
        let back = c.load(id)
        #expect(back?.messages.map(\.id) == m.map(\.id))
        #expect(back?.reading == r)
        #expect(back?.draft == "half a thought")
    }

    @Test func emptySaveNeverWipesARealCopy() {
        let c = cache()
        let id = ConversationCache.id(server: "s", profile: "p", session: "k")
        c.save(CachedConversation(messages: rows("keep me"), reading: nil, draft: nil, savedAt: Date()), id: id)
        c.save(CachedConversation(messages: [], reading: nil, draft: nil, savedAt: Date()), id: id)
        #expect(c.load(id)?.messages.count == 1)
    }

    @Test func sampleRowsAreNeverKept() {
        let c = cache()
        let id = ConversationCache.id(server: "s", profile: "p", session: "k")
        c.save(CachedConversation(messages: ChatMessage.mock, reading: nil, draft: nil, savedAt: Date()), id: id)
        #expect(c.load(id) == nil)
    }

    @Test func removeAndRemoveAllForServer() {
        let c = cache()
        let a = ConversationCache.id(server: "s1", profile: "p", session: "1")
        let b = ConversationCache.id(server: "s1", profile: "p", session: "2")
        let o = ConversationCache.id(server: "s2", profile: "p", session: "1")
        for id in [a, b, o] { c.save(CachedConversation(messages: rows("x"), reading: nil, draft: nil, savedAt: Date()), id: id) }
        c.remove(a)
        #expect(c.load(a) == nil && c.load(b) != nil)
        c.removeAll(server: "s1")
        #expect(c.load(b) == nil && c.load(o) != nil)
    }

    @Test func lastConversationIsRemembered() {
        let c = cache()
        c.lastID = "s|p|k"
        #expect(c.lastID == "s|p|k")
        c.remove("s|p|k")
        #expect(c.lastID == nil)
    }

    @Test func backgroundRunTracksToolsAndEnds() {
        var run = BackgroundRun(cacheID: "i", storedKey: "k", runtimeID: "r1", activityID: nil, startedAt: nil,
                                tools: [], base: .none, delegation: DelegationLedger(), now: Date())
        run.apply(["type": "tool.start", "session_id": "r1",
                   "payload": ["tool_id": "t1", "name": "web_search", "args": ["query": "dutch tax"]]], now: Date())
        #expect(run.line() == "Looking up dutch tax")
        run.apply(["type": "tool.complete", "session_id": "r1", "payload": ["tool_id": "t1"]], now: Date())
        #expect(run.line() == "Thinking")
        run.apply(["type": "tool.start", "session_id": "other", "payload": ["tool_id": "x", "name": "terminal"]], now: Date())
        #expect(run.tools.isEmpty)
        run.requestArrived(now: Date())
        #expect(run.line() == "Waiting for your approval")
        run.apply(["type": "error", "session_id": "r1", "payload": [:]], now: Date())
        #expect(run.finished == .failed)
        #expect(run.line() == nil)
    }

    @Test func silentBackgroundRunGoesStale() {
        let t = Date()
        let run = BackgroundRun(cacheID: "i", storedKey: "k", runtimeID: nil, activityID: nil, startedAt: nil,
                                tools: [], base: .thinking, delegation: DelegationLedger(), now: t)
        #expect(!run.isStale(now: t.addingTimeInterval(60)))
        #expect(run.isStale(now: t.addingTimeInterval(BackgroundRun.silence + 1)))
    }

    @Test func commandNarrationNamesThePurposeNeverTheText() {
        #expect(LiveStatus.shellPhrase("git diff --stat") == "Reviewing repository changes")
        #expect(LiveStatus.shellPhrase("cd app && pytest -q tests/") == "Checking test results")
        #expect(LiveStatus.shellPhrase("xcodebuild test -scheme X") == "Checking test results")
        #expect(LiveStatus.shellPhrase("curl -H 'Authorization: Bearer SECRET' https://x") == "Fetching data from the web")
        #expect(LiveStatus.shellPhrase("npm install") == "Installing dependencies")
        #expect(LiveStatus.shellPhrase("frobnicate --now") == "Running a command")
        #expect(LiveStatus.shellPhrase(nil) == "Running a command")
        // A pipeline ending in a counter counts what feeds it.
        #expect(LiveStatus.shellPhrase("find /Users/someone/Documents/Vault/Rules -type f -name '*.md' | wc -l") == "Counting files")
        #expect(LiveStatus.shellPhrase("grep -r TODO src | wc -l") == "Counting matches")
        #expect(LiveStatus.shellPhrase("wc -l notes.txt") == "Counting lines")
        for c in ["git log SECRET", "curl SECRET", "frobnicate SECRET"] {
            #expect(!LiveStatus.shellPhrase(c).contains("SECRET"))
        }
    }
}


@MainActor
@Suite("Host notices are never his words")
struct HostNoticeTests {
    private let body = """
    [IMPORTANT: Background process proc_1 completed normally (exit code 0).
    Command: cd /Users/sam/Developer && TOKEN=hunter2 ./run-tests.sh
    Output:
    FULL Failed 208 3 0
    ]

    [INTERNAL NOTIFICATION — generated by the Hermes gateway, not written by a human user.]
    """

    private func row(_ kind: String?, _ text: String, meta: [String: Any] = [:]) -> [String: Any] {
        var r: [String: Any] = ["role": "user", "content": text, "messageId": "m1"]
        if let kind { r["display_kind"] = kind }
        if !meta.isEmpty { r["display_metadata"] = meta }
        return r
    }

    @Test("A finished process becomes a card without its command, and its exit code is not a verdict")
    func processCard() throws {
        let m = try #require(HermesChat.chatMessage(from: row("process_complete", body,
            meta: ["display_text": "Background Process Finished: cd /Users/sam/Developer && TOKEN=hunter2 ./run-t..."])))
        #expect(!m.isUser)
        let c = try #require(m.completion)
        #expect(c.title == "Background Process Finished")
        #expect(c.process == true && c.exitCode == 0)
        #expect(c.summary == "Exited with code 0")
        #expect(c.report.contains("Failed 208 3 0"))
        #expect(!c.report.contains("hunter2") && !c.report.contains("INTERNAL NOTIFICATION"))
        #expect(!m.text.contains("hunter2"))
    }

    @Test("A failing exit keeps its code; a missing title falls back to a plain one")
    func failureAndFallback() throws {
        let c = try #require(HermesChat.chatMessage(from: row("process_complete",
            "[IMPORTANT: Background process proc_2 failed (exit code 2).\nCommand: x\nOutput:\nboom\n]"))?.completion)
        #expect(c.exitCode == 2 && c.title == "Background process finished" && c.report == "boom")
    }

    @Test("The host's own bookkeeping rows never become his bubbles")
    func machinery() {
        for kind in ["internal_notification", "auto_continue", "model_switch", "hidden"] {
            #expect(HermesChat.chatMessage(from: row(kind, "[System: anything]")) == nil)
        }
    }

    @Test("A real message that quotes the same words stays his, and an old cached card still decodes")
    func genuineAndCache() throws {
        let m = try #require(HermesChat.chatMessage(from: row(nil, "Why did it say: Background process proc_9 completed normally (exit code 0)?")))
        #expect(m.isUser && m.completion == nil && m.text.contains("proc_9"))
        let old = Data(#"{"title":"Background delegation finished","report":""}"#.utf8)
        let c = try JSONDecoder().decode(DelegationCompletion.self, from: old)
        #expect(c.process == nil && c.exitCode == nil)
    }

    @Test("A process notice on the live turn start is a card too")
    func liveStart() throws {
        let c = try #require(DelegationCompletion.from(start: ["display_kind": "process_complete",
            "display_text": "Background Process Failed (exit 1): make", "text": body]))
        #expect(c.process == true && c.title == "Background Process Failed (exit 1)")
    }
}

@MainActor
@Suite("Background work keeps the conversation working")
struct BackgroundWorkTests {
    @Test("Only processes the host lists as running count, and no command text reaches the status")
    func roster() {
        let reply: [String: Any] = ["processes": [
            ["session_id": "proc_a", "command": "TOKEN=hunter2 xcodebuild test -scheme Hermes", "status": "running"],
            ["session_id": "proc_b", "command": "ls", "status": "exited", "exit_code": 0],
            ["command": "no id", "status": "running"],
        ]]
        let running = HermesChat.runningProcesses(from: reply)
        #expect(running.map(\.id) == ["proc_a"])
        let line = HermesChat.backgroundLine(running)
        #expect(line == "Background: Checking test results")
        #expect(!(line ?? "").contains("hunter2"))
        #expect(HermesChat.runningProcesses(from: [:]).isEmpty)
    }

    @Test("A plain fallback, a count for several, nothing for none")
    func phrasing() {
        #expect(HermesChat.backgroundLine([.init(id: "1", command: nil)]) == "Running a background task")
        #expect(HermesChat.backgroundLine([.init(id: "1", command: nil), .init(id: "2", command: "ls")]) == "2 background tasks running")
        #expect(HermesChat.backgroundLine([]) == nil)
    }

    @Test("After the turn the line stays; during it the model's own work wins; Stop wins over both")
    func priority() {
        let bg = "Background: Building the project"
        #expect(LiveStatus.line(tools: [], subagents: 0, base: .none, stopping: false, turnActive: false, background: bg) == bg)
        #expect(LiveStatus.line(tools: [], subagents: 0, base: .thinking, stopping: false, turnActive: true, background: bg) == "Thinking")
        #expect(LiveStatus.line(tools: [], subagents: 0, base: .none, stopping: true, turnActive: false, background: bg) == "Stopping")
        #expect(LiveStatus.line(tools: [], subagents: 0, base: .none, stopping: false, turnActive: false, background: nil) == nil)
    }
}

@MainActor
@Suite("A file sent from Desktop reaches the transcript")
struct DesktopFileTests {
    /// The shape of a real Desktop row: the file's reference, what he typed,
    /// then the host's attached-context footer with the file's text.
    private let sent = """
    @file:Downloads/backlog.md

    Continue from the checkpoint using the attached backlog.

    Work in priority order.

    --- Attached Context ---

    📄 @file:Downloads/backlog.md (8418 tokens)
    ```markdown
    # Backlog

    ```swift
    let x = 1
    ```

    - item
    ```
    """

    @Test("The display projection's `text` key and `row_id` are read like `content` and `messageId`")
    func displayRow() throws {
        let m = try #require(HermesChat.chatMessage(from: ["role": "user", "text": sent, "row_id": 41, "timestamp": 1_781_000_000.0]))
        #expect(m.isUser && m.serverID == "row-41")
        #expect(m.text == "Continue from the checkpoint using the attached backlog.\n\nWork in priority order.")
        let a = try #require(m.attachments.first)
        #expect(m.attachments.count == 1 && a.name == "backlog.md" && a.isPaste == false && a.tokens == 8418)
        #expect(a.content?.contains("let x = 1") == true && a.content?.hasSuffix("- item") == true)
    }

    @Test("An attachment-only message and two files both become cards")
    func onlyAndMany() throws {
        let only = try #require(HermesChat.chatMessage(from: ["role": "user", "content":
            "@file:a.md\n\n--- Attached Context ---\n\n📄 @file:a.md (3 tokens)\n```\nhi\n```", "messageId": "m"]))
        #expect(only.text.isEmpty && only.attachments.map(\.name) == ["a.md"])
        let two = try #require(HermesChat.chatMessage(from: ["role": "user", "content":
            "@file:a.md\n\n@file:b.json\n\nLook at both\n\n--- Attached Context ---\n\n📄 @file:a.md (3 tokens)\n```\nhi\n```\n\n📄 @file:b.json (5 tokens)\n```json\n{\"k\": 1}\n```", "messageId": "m"]))
        #expect(two.text == "Look at both" && two.attachments.map(\.name) == ["a.md", "b.json"])
        #expect(two.attachments[1].content == "{\"k\": 1}")
    }

    @Test("A message that only names a path in prose stays plain text")
    func prose() throws {
        let m = try #require(HermesChat.chatMessage(from: ["role": "user", "content": "please read @file:notes.md when you can", "messageId": "m"]))
        #expect(m.attachments.isEmpty && m.text.contains("@file:notes.md"))
    }
}

@MainActor
@Suite("Composing with attachments")
struct ComposerAttachmentTests {
    @Test("A long paste is found as the one inserted run; typing and dictation chunks are not")
    func insertion() {
        let big = String(repeating: "word ", count: 400)
        #expect(ComposerAttachment.inserted(old: "hi ", new: "hi " + big) == big)
        #expect(ComposerAttachment.inserted(old: "ab", new: "a" + big + "b") == big)
        #expect(ComposerAttachment.inserted(old: "hello", new: "hellox") == "x")
        #expect(ComposerAttachment.inserted(old: "hello", new: "jello!") == nil)
        #expect(ComposerAttachment.inserted(old: "abc", new: "ab") == nil)
        #expect("x".count < ComposerAttachment.pasteThreshold && big.count >= ComposerAttachment.pasteThreshold)
    }

    @Test("A paste is named like the host's own pastes, so history shows it as pasted content")
    func pasteName() throws {
        let a = ComposerAttachment.paste("body", at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(a.name.hasPrefix("pasted_content_") && a.name.hasSuffix(".txt") && a.text == "body")
        #expect(a.shown.isPaste && a.shown.content == "body")
        // The host's echo of the staged paste parses back to the same kind of card.
        let echoed = try #require(HermesChat.chatMessage(from: ["role": "user", "messageId": "m", "content":
            "@file:.hermes/composer-pastes/\(a.name)\n\nsummarise\n\n--- Attached Context ---\n\n📄 @file:.hermes/composer-pastes/\(a.name) (2 tokens)\n```\nbody\n```"]))
        #expect(echoed.text == "summarise" && echoed.attachments.first?.isPaste == true)
    }

    @Test("The sent text is the references, a blank line, then the words; attachment-only has no stray gaps")
    func composed() {
        #expect(HermesChat.composedText(refs: ["@file:a.md", "@file:b.md"], text: "look") == "@file:a.md\n\n@file:b.md\n\nlook")
        #expect(HermesChat.composedText(refs: ["@file:a.md"], text: "") == "@file:a.md")
        #expect(HermesChat.composedText(refs: [], text: "hi") == "hi")
    }

    @Test("Mime types follow the extension")
    func mime() {
        #expect(ComposerAttachment.mime(of: "x.md") == "text/markdown")
        #expect(ComposerAttachment.mime(of: "x.PDF") == "application/pdf")
        #expect(ComposerAttachment.mime(of: "x.bin") == "application/octet-stream")
    }
}

@MainActor
@Suite("The typing dots stay at the end")
struct TypingPlaceholderTests {
    @Test("A row arriving while the reply is awaited lands above the empty placeholder")
    func above() {
        let user = ChatMessage(isUser: true, text: "go")
        let dots = ChatMessage(isUser: false, text: "")
        var question = ChatMessage(isUser: false, text: "")
        question.request = PendingRequest(kind: .clarify, envelopeID: "e", requestID: "e")
        let notice = ChatMessage(isUser: false, text: "Looking at it.")
        #expect(ConversationMerge.appending(notice, to: [user, dots], streamingID: dots.id) == 1)
        #expect(ConversationMerge.appending(question, to: [user, dots], streamingID: dots.id) == 1)
        // The placeholder itself, a reply that has text, and no reply at all append as usual.
        #expect(ConversationMerge.appending(dots, to: [user], streamingID: dots.id) == 1)
        var writing = dots; writing.text = "Hello"
        #expect(ConversationMerge.appending(notice, to: [user, writing], streamingID: writing.id) == 2)
        #expect(ConversationMerge.appending(notice, to: [user, dots], streamingID: nil) == 2)
    }
}

@MainActor
@Suite("The typing indicator stays at the live edge")
struct LiveEdgeTypingTests {
    @Test("An outgoing row lands above the empty placeholder")
    func outgoingAbovePlaceholder() {
        let user = ChatMessage(isUser: true, text: "first")
        let dots = ChatMessage(isUser: false, text: "")
        let next = ChatMessage(isUser: true, text: "and the budget?")
        let merged = ConversationMerge.insert(next, into: [user, dots], streamingID: dots.id)
        #expect(merged.map(\.id) == [user.id, next.id, dots.id])
        #expect(merged.last?.id == dots.id)
    }

    @Test("A row that already follows the placeholder pulls it back to the live edge")
    func placeholderReturnsToLiveEdge() {
        let user = ChatMessage(isUser: true, text: "first")
        let dots = ChatMessage(isUser: false, text: "")
        let stale = ChatMessage(isUser: false, text: "Looking at it.")
        let next = ChatMessage(isUser: true, text: "second")
        let merged = ConversationMerge.insert(next, into: [user, dots, stale], streamingID: dots.id)
        #expect(merged.last?.id == dots.id)
        #expect(merged.map(\.id) == [user.id, next.id, stale.id, dots.id])
    }

    @Test("A placeholder with words is part of the thread and stays where it is")
    func writingPlaceholderStays() {
        let user = ChatMessage(isUser: true, text: "first")
        let writing = ChatMessage(isUser: false, text: "Hel")
        let next = ChatMessage(isUser: true, text: "second")
        let merged = ConversationMerge.insert(next, into: [user, writing], streamingID: writing.id)
        #expect(merged.map(\.id) == [user.id, writing.id, next.id])
    }

    @Test("atLiveEdge moves only the empty placeholder")
    func atLiveEdgeMovesEmptyOnly() {
        let user = ChatMessage(isUser: true, text: "first")
        let dots = ChatMessage(isUser: false, text: "")
        let stale = ChatMessage(isUser: false, text: "Looking at it.")
        let moved = ConversationMerge.atLiveEdge([user, dots, stale], streamingID: dots.id)
        #expect(moved.last?.id == dots.id)
        let writing = ChatMessage(isUser: false, text: "Hello")
        let kept = ConversationMerge.atLiveEdge([user, writing, stale], streamingID: writing.id)
        #expect(kept.map(\.id) == [user.id, writing.id, stale.id])
    }
}

@MainActor
@Suite("Unread follows the conversation on screen")
struct ConversationUnreadTests {
    @Test("The conversation on screen is the one whose mark is cleared")
    func shownConversationIsRead() {
        let address = "http://127.0.0.1:1234"
        let key = "session-a"
        let shown = HermesChat.cacheID(address, "default", key)
        #expect(HermesChat.readKey(shownID: shown, address: address, profile: "default", storedKey: key) == key)
    }

    @Test("Another conversation keeps its badge")
    func otherConversationKeepsBadge() {
        let address = "http://127.0.0.1:1234"
        let shown = HermesChat.cacheID(address, "default", "session-a")
        #expect(HermesChat.readKey(shownID: shown, address: address, profile: "default", storedKey: "session-b") == nil)
    }

    @Test("Nothing on screen clears nothing")
    func nothingShownClearsNothing() {
        #expect(HermesChat.readKey(shownID: nil, address: "a", profile: "p", storedKey: "k") == nil)
        #expect(HermesChat.readKey(shownID: "x", address: nil, profile: "p", storedKey: "k") == nil)
        #expect(HermesChat.readKey(shownID: "x", address: "a", profile: "p", storedKey: nil) == nil)
    }

    @Test("Marking one conversation read leaves the others unread")
    func marksOneConversation() {
        let h = ChatHarness()
        h.chat.sessions = [
            HermesSessionRow(id: "a", title: "A", source: "gui", messageCount: 1,
                            lastActive: nil, isActive: false, pinned: false, unread: true),
            HermesSessionRow(id: "b", title: "B", source: "gui", messageCount: 1,
                            lastActive: nil, isActive: false, pinned: false, unread: true),
        ]
        h.chat.markRead("a")
        #expect(h.chat.sessions.first { $0.id == "a" }?.unread == false)
        #expect(h.chat.sessions.first { $0.id == "b" }?.unread == true)
    }
}

@MainActor
@Suite("Foregrounding resumes the conversation on screen")
struct ForegroundResumeTests {
    @Test("A live parked run of the conversation on screen is adopted at once")
    func adoptsParkedRun() {
        let h = ChatHarness()
        let address = "http://127.0.0.1:1234"
        let key = "session-a"
        let cache = HermesChat.cacheID(address, "default", key)
        h.chat.storedKey = key
        h.chat.shownID = cache
        let run = BackgroundRun(cacheID: cache, storedKey: key, runtimeID: "rt", activityID: nil,
                               startedAt: Date(), tools: [], base: .thinking,
                               delegation: DelegationLedger(), now: Date())
        h.chat.backgroundRuns = [cache: run]
        h.chat.foregroundResume()
        #expect(h.chat.isStreaming)
        #expect(h.messages.last?.text.isEmpty == true)
        #expect(h.presence.liveStep != nil)
    }

    @Test("A parked run of another conversation is left alone")
    func doesNotAdoptOtherConversation() {
        let h = ChatHarness()
        let address = "http://127.0.0.1:1234"
        h.chat.storedKey = "session-a"
        h.chat.shownID = HermesChat.cacheID(address, "default", "session-a")
        let run = BackgroundRun(cacheID: HermesChat.cacheID(address, "default", "session-b"),
                               storedKey: "session-b", runtimeID: "rt", activityID: nil,
                               startedAt: Date(), tools: [], base: .thinking,
                               delegation: DelegationLedger(), now: Date())
        h.chat.backgroundRuns = [HermesChat.cacheID(address, "default", "session-b"): run]
        h.chat.foregroundResume()
        #expect(!h.chat.isStreaming)
    }

    @Test("A finished parked run is not adopted")
    func doesNotAdoptFinishedRun() {
        let h = ChatHarness()
        let address = "http://127.0.0.1:1234"
        let key = "session-a"
        let cache = HermesChat.cacheID(address, "default", key)
        h.chat.storedKey = key
        h.chat.shownID = cache
        var run = BackgroundRun(cacheID: cache, storedKey: key, runtimeID: "rt", activityID: nil,
                               startedAt: Date(), tools: [], base: .thinking,
                               delegation: DelegationLedger(), now: Date())
        run.finished = .completed
        h.chat.backgroundRuns = [cache: run]
        h.chat.foregroundResume()
        #expect(!h.chat.isStreaming)
    }

    @Test("The decision needs the shown conversation, a live run, and no stream in progress")
    func decision() {
        let run = BackgroundRun(cacheID: "c1", storedKey: "k1", runtimeID: "rt", activityID: nil,
                               startedAt: Date(), tools: [], base: .thinking,
                               delegation: DelegationLedger(), now: Date())
        #expect(HermesChat.ForegroundResume.adoptsParkedRun(shownID: "c1", parked: ["c1": run], alreadyStreaming: false))
        #expect(!HermesChat.ForegroundResume.adoptsParkedRun(shownID: "c2", parked: ["c1": run], alreadyStreaming: false))
        #expect(!HermesChat.ForegroundResume.adoptsParkedRun(shownID: "c1", parked: ["c1": run], alreadyStreaming: true))
        #expect(!HermesChat.ForegroundResume.adoptsParkedRun(shownID: nil, parked: ["c1": run], alreadyStreaming: false))
        var finished = run
        finished.finished = .failed
        #expect(!HermesChat.ForegroundResume.adoptsParkedRun(shownID: "c1", parked: ["c1": finished], alreadyStreaming: false))
        var stale = run
        stale.lastEvent = Date().addingTimeInterval(-(BackgroundRun.silence + 1))
        #expect(!HermesChat.ForegroundResume.adoptsParkedRun(shownID: "c1", parked: ["c1": stale], alreadyStreaming: false))
    }
}

@Suite("Turn latency is content-free")
struct TurnLatencyTests {
    @Test("Phases are recorded in order, once each, with durations")
    func recordsPhases() {
        var trace = TurnLatency()
        trace.mark(.submitted)
        trace.markOnce(.firstEvent)
        trace.markOnce(.firstEvent)
        trace.mark(.firstVisible)
        trace.markOnce(.narration)
        trace.mark(.completed)
        #expect(trace.events.map(\.phase) == [.submitted, .firstEvent, .firstVisible, .narration, .completed])
        #expect(trace.events.allSatisfy { $0.milliseconds >= 0 })
        #expect(trace.totalMilliseconds >= 0)
    }

    @Test("The log line carries phases and durations only, never content")
    func lineHasNoContent() {
        var trace = TurnLatency()
        trace.mark(.submitted)
        trace.mark(.firstVisible)
        let line = trace.line
        #expect(line.contains("turn-latency"))
        #expect(line.contains("submitted:"))
        #expect(line.contains("firstVisible:"))
        #expect(!line.contains("{"))
        #expect(!line.contains("}"))
        #expect(!line.contains("quarterly"))
    }
}

@MainActor
@Suite("Waveform")
struct WaveformMeterTests {
    private func chop(_ audio: [Float], into chunk: Int, rate: Double = 48000) -> [Float] {
        let slicer = LevelSlicer()
        var out: [Float] = []
        var i = 0
        while i < audio.count {
            let n = min(chunk, audio.count - i)
            audio.withUnsafeBufferPointer { out += slicer.feed($0.baseAddress! + i, count: n, rate: rate) }
            i += n
        }
        return out
    }

    @Test("A bar is a fixed stretch of audio however the buffers are cut, and keeps its loudest 20 ms")
    func slicer() {
        var audio = [Float](repeating: 0.0003, count: 48000)
        for i in 20000..<20960 { audio[i] = 0.2 }
        let a = chop(audio, into: 4800), b = chop(audio, into: 777), c = chop(audio, into: 8192)
        #expect(a == b && b == c)
        #expect(a.count == 8)
        #expect(a.filter { $0 > -20 }.count == 1)
        #expect(a.filter { $0 < -60 }.count == 7)
    }

    private func run(_ db: [Float]) -> [Float] {
        var n = LevelNormalizer()
        return db.map { n.level(db: $0, dt: Float(WaveformMeter.slice)) }
    }

    @Test("Silence and steady room noise stay flat")
    func flat() {
        #expect(run([Float](repeating: -72, count: 50)).allSatisfy { $0 < 0.05 })
        #expect(run([Float](repeating: -52, count: 80)).suffix(40).allSatisfy { $0 < 0.1 })
    }

    @Test("Quiet speech still fills the bar, and pauses between words drop away")
    func quietSpeech() {
        let room = [Float](repeating: -70, count: 10)
        let speech = (0..<40).map { $0 % 3 == 2 ? Float(-58) : Float(-42) }
        let levels = run(room + speech).suffix(15)
        #expect(levels.max()! > 0.85)
        #expect(levels.min()! < 0.35)
    }

    @Test("A loud sound stands taller than the speech before it, then the scale settles back")
    func loud() {
        let words: (Int) -> [Float] = { n in (0..<n).map { $0 % 2 == 0 ? -38 : -54 } }
        let levels = run(words(40) + [-10] + words(80))
        let steady = levels[38]
        #expect(steady > 0.6)
        #expect(levels[40] == 1)
        #expect(levels[41] < steady - 0.2)
        #expect(levels[41 + 76] > steady - 0.1)
    }

    @Test("Bars are added newest last, ease down gently and never exceed the capacity")
    func meter() {
        let meter = WaveformMeter()
        meter.add(decibels: [-70, -20, -70])
        #expect(meter.total == 3 && meter.levels.count == 3)
        #expect(meter.levels[1] > 0.8)
        #expect(meter.levels[2] > 0.4 && meter.levels[2] < meter.levels[1])
        meter.add(decibels: [Float](repeating: -30, count: WaveformMeter.capacity + 10))
        #expect(meter.levels.count == WaveformMeter.capacity)
        #expect(meter.total == WaveformMeter.capacity + 13)
        meter.reset()
        #expect(meter.levels.isEmpty && meter.total == 0)
    }

    @Test("Bars sit eight points apart, the newest flush right, heights from a dot to twenty points")
    func layout() {
        let levels: [Float] = (0..<30).map { Float($0 % 5) / 4 }
        let bars = WaveformView.layout(levels: levels, total: 30, shown: 30, width: 200)
        #expect(bars.count == 25)
        #expect(bars[0].x == 200 - WaveformView.bar)
        for pair in zip(bars, bars.dropFirst()) { #expect(abs((pair.0.x - pair.1.x) - 8) < 0.001) }
        #expect(bars.dropFirst().allSatisfy { $0.height >= 4 && $0.height <= 20 })
        #expect(bars.contains { $0.height == 20 } && bars.contains { $0.height == 4 })
        let half = WaveformView.layout(levels: levels, total: 30, shown: 30.5, width: 200)
        #expect(abs(half[0].x - (200 - 4 - 4)) < 0.001)
        #expect(half[0].height > 4 && half[0].opacity < 1)
        #expect(WaveformView.layout(levels: [], total: 0, shown: 0, width: 200).isEmpty)
        #expect(WaveformView.layout(levels: [1, 1], total: 2, shown: 1, width: 200).count == 1)
    }

    @Test("The scroll follows one bar behind the newest and catches up when it lags")
    func scroll() {
        let s = WaveformScroll()
        #expect(s.advance(to: 1, now: 0) == 0)
        _ = s.advance(to: 6, now: 0.016)
        let a = s.advance(to: 6, now: 0.032)
        #expect(a > 0 && a <= 5)
        var t = 0.032
        for _ in 0..<120 { t += 0.016; _ = s.advance(to: 6, now: t) }
        #expect(abs(s.shown - 5) < 0.01)
    }

    @Test("Dictation starts idle and discard with nothing recording changes nothing")
    func idle() {
        let d = Dictation()
        #expect(d.phase == .idle && d.startedAt == nil)
        d.discard(); d.finish()
        #expect(d.phase == .idle)
        #expect(RecordingPanel.button == 32)
    }
}

@Suite("Live steering and honest queues")
@MainActor
struct LiveSteeringTests {
    @Test("An idle send reserves the typing row before the first layout pass")
    func synchronousTypingRow() async throws {
        let h = ChatHarness()
        h.chat.attachForSubmissionTest()
        h.gateway.reply = ["status": "queued"]
        h.chat.submit(text: "Follow up")
        let id = h.chat.streamingMessageID
        let started = h.chat.isStreaming
        await h.settle()
        #expect(started)
        #expect(id != nil)
        #expect(h.chat.streamingMessageID == id)
    }

    private func busy(_ h: ChatHarness, generation: Int? = 7, canonical: Bool = true) {
        h.chat.attachForSubmissionTest()
        h.gateway.canonical = canonical
        h.gateway.reply = ["status": "queued"]
        var payload: [String: Any] = ["running": true]
        if let generation { payload["execution_generation"] = generation }
        h.chat.handleEvent(["type": "session.info", "session_id": "rt", "payload": payload])
    }

    @Test("A busy session takes the words with the host execution generation")
    func steersWithGeneration() async throws {
        let h = ChatHarness()
        busy(h)
        h.gateway.reply = ["status": "queued", "execution_generation": 7, "authority_epoch": 1]
        let admitted = await h.chat.submit(text: "Use the smaller file", attachments: [])
        await h.settle()
        #expect(admitted)
        #expect(h.gateway.calls.map(\.method) == ["session.steer"])
        let params = try #require(h.gateway.calls.first?.params)
        #expect(params["execution_generation"] as? Int == 7)
        #expect(params["text"] as? String == "Use the smaller file")
        #expect(params["session_id"] as? String == "rt")
    }

    @Test("Without a generation a canonical send queues instead of guessing")
    func queuesWithoutGeneration() async {
        let h = ChatHarness()
        busy(h, generation: nil)
        let admitted = await h.chat.submit(text: "next", attachments: [])
        await h.settle()
        #expect(admitted)
        #expect(h.gateway.calls.map(\.method) == ["prompt.submit"])
        #expect(h.gateway.calls.first?.params["text"] as? String == "next")
        #expect(h.gateway.calls.first?.params["queued"] as? Bool == true)
    }

    @Test("A legacy busy send queues instead of steering without a generation fence")
    func legacyBusyQueues() async {
        let h = ChatHarness()
        h.chat.attachForSubmissionTest()
        h.gateway.canonical = false
        h.gateway.reply = ["status": "queued"]
        h.chat.handleEvent(["type": "session.info", "session_id": "rt",
                            "payload": ["running": true, "execution_generation": 7]])
        let admitted = await h.chat.submit(text: "next", attachments: [])
        await h.settle()
        #expect(admitted)
        #expect(h.gateway.calls.map(\.method) == ["prompt.submit"])
        #expect(h.gateway.calls.first?.params["text"] as? String == "next")
    }

    @Test("A rejection that does not prove non-delivery is not sent again")
    func ambiguousRejectionIsNotRetried() async {
        let h = ChatHarness()
        busy(h)
        h.gateway.reply = ["status": "rejected"]
        let admitted = await h.chat.submit(text: "again", attachments: [])
        await h.settle()
        #expect(admitted)
        #expect(h.gateway.calls.map(\.method) == ["session.steer"])
    }

    @Test("An explicit not-delivered rejection queues the next turn")
    func refusedDeliveryQueues() async {
        let h = ChatHarness()
        busy(h)
        h.gateway.reply = ["status": "rejected", "delivered": false]
        let admitted = await h.chat.submit(text: "again", attachments: [])
        await h.settle()
        #expect(admitted)
        #expect(h.gateway.calls.map(\.method) == ["session.steer", "prompt.submit"])
        #expect(h.gateway.calls.last?.params["text"] as? String == "again")
        #expect(h.gateway.calls.last?.params["queued"] as? Bool == true)
    }

    @Test("A picture on a busy session is queued as the next turn, not steered")
    func attachmentsQueueWhileBusy() async {
        let h = ChatHarness()
        busy(h)
        let image = ComposerAttachment(kind: .image, name: "a.png", data: Data([1, 2, 3]), thumbnail: nil)
        let admitted = await h.chat.submit(text: "look", attachments: [image])
        await h.settle()
        #expect(admitted)
        #expect(h.gateway.calls.map(\.method) == ["image.attach_bytes", "prompt.submit"])
        #expect(h.gateway.calls.last?.params["text"] as? String == "look")
        #expect(h.gateway.calls.last?.params["queued"] as? Bool == true)
    }

    @Test("An idle message is a normal turn, not a steer")
    func idleIsANormalTurn() async {
        let h = ChatHarness()
        h.chat.attachForSubmissionTest()
        h.gateway.canonical = true
        h.gateway.reply = ["status": "queued"]
        let admitted = await h.chat.submit(text: "hello", attachments: [])
        await h.settle()
        #expect(admitted)
        #expect(h.gateway.calls.map(\.method) == ["prompt.submit"])
    }

    @Test("A refused upload returns false and sends nothing")
    func failedUploadReturnsFalse() async {
        let h = ChatHarness()
        h.chat.attachForSubmissionTest()
        h.gateway.reply = ["attached": false]
        let image = ComposerAttachment(kind: .image, name: "a.png", data: Data([1]), thumbnail: nil)
        let admitted = await h.chat.submit(text: "x", attachments: [image])
        await h.settle()
        #expect(admitted == false)
        #expect(h.gateway.calls.map(\.method) == ["image.attach_bytes"])
    }

    @Test("A file the host will not reference sends nothing")
    func fileReferenceFailureSendsNothing() async {
        let h = ChatHarness()
        h.chat.attachForSubmissionTest()
        h.gateway.reply = ["ref_text": ""]
        let file = ComposerAttachment(kind: .file, name: "a.txt", data: Data("x".utf8), thumbnail: nil)
        let admitted = await h.chat.submit(text: "x", attachments: [file])
        await h.settle()
        #expect(admitted == false)
        #expect(h.gateway.calls.map(\.method) == ["file.attach"])
    }
}


@Suite("Permission target presentation")
struct PermissionTargetTests {
    @Test func explicitServiceAndPrivacy() throws {
        let target = try #require(PermissionTarget.from(params: [
            "kind": "network", "website": "https://mail.google.com/path?token=secret#fragment"
        ]))
        #expect(target.host == "mail.google.com")
        #expect(target.brand == "gmail")
        #expect(target.label == "mail.google.com")
        let encoded = try JSONEncoder().encode(target)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("secret"))
        #expect(try JSONDecoder().decode(PermissionTarget.self, from: encoded) == target)
        #expect(PermissionTarget.from(params: ["description": "Gmail"]) == nil)
        #expect(PermissionTarget.from(params: ["website": "https://gmail.com.example.org"])?.brand == nil)
    }

    @Test func fileIdentityAndLegacyDecode() throws {
        let target = try #require(PermissionTarget.from(params: ["kind": "access", "file_path": "/Users/example/private/notes.md"]))
        #expect(target.fileName == "notes.md")
        #expect(target.symbol == "folder")
        var entry = ProfileActivity(title: "Permission", summary: "Test")
        entry.permissionTarget = target
        let data = try JSONEncoder().encode(entry)
        #expect(try JSONDecoder().decode(ProfileActivity.self, from: data).permissionTarget == target)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "permissionTarget")
        let oldData = try JSONSerialization.data(withJSONObject: legacy)
        #expect(try JSONDecoder().decode(ProfileActivity.self, from: oldData).permissionTarget == nil)
    }
}

@MainActor
@Suite("Activity artwork uses confirmed operation evidence")
struct ActivityArtworkTests {
    @Test func classifyKnownOperationsOnly() {
        #expect(ActivityWork.iconKind(name: "mcp__gmail__send_email", args: nil) == .mail)
        #expect(ActivityWork.iconKind(name: "mcp__gmail__create_draft", args: nil) == nil)
        #expect(ActivityWork.iconKind(name: "terminal", args: ["command": "send email"]) == nil)
        #expect(ActivityWork.iconKind(name: "cronjob", args: ["action": "create", "schedule": ["kind": "once"]]) == .reminder)
        #expect(ActivityWork.iconKind(name: "cronjob", args: ["action": "create", "schedule": ["kind": "interval"]]) == .routine)
        #expect(ActivityWork.iconKind(name: "cronjob", args: ["action": "list"]) == nil)
    }

    @Test func successIconRequiresConfirmedResult() throws {
        var work = ActivityWork(phase: .complete)
        let call = ActivityWork.Call(id: "send", title: "Sending email", iconKind: .mail,
                                     result: .init(verdict: .succeeded), wireVerdict: true)
        work.calls = [call]
        var activity = ProfileActivity(title: "Task", summary: "", work: work)
        #expect(ActivityArtwork.settledKind(for: activity) == .mail)
        // Exact-ID host history can supply an explicit successful result
        // without the original live event; an unknown result cannot.
        activity.work?.calls[0].wireVerdict = false
        #expect(ActivityArtwork.settledKind(for: activity) == .mail)
        activity.work?.calls[0].result?.verdict = .unknown
        #expect(ActivityArtwork.settledKind(for: activity) == .task)
        activity.work?.calls[0].wireVerdict = true
        activity.work?.calls[0].result?.verdict = .failed
        #expect(ActivityArtwork.settledKind(for: activity) == .task)
        activity.work?.calls[0].result?.verdict = .succeeded
        activity.outcome = "Failed"
        #expect(ActivityArtwork.settledKind(for: activity) == .task)
        let encoded = try JSONEncoder().encode(call)
        #expect(try JSONDecoder().decode(ActivityWork.Call.self, from: encoded).iconKind == .mail)
    }
}


// MARK: Security and delivery regression gate
@Suite("Durable delivery and connection isolation")
@MainActor
struct SecurityReliabilityTests {
    private func cache() -> ConversationCache {
        ConversationCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-security-tests-\(UUID().uuidString)", isDirectory: true))
    }

    private func server(address: String = "https://hermes.example", user: String = "test",
                        install: String? = "verified-install", profile: String = "default") -> StoredHermesServer {
        StoredHermesServer(address: address, username: user, password: "",
                           installID: install, version: "0.21.4", profile: profile)
    }

    private func fixture(_ cache: ConversationCache, connected: Bool = false) -> ChatHarness {
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server(), connected: connected)
        let h = ChatHarness(cache: cache, connection: connection)
        h.chat.storedKey = "durable-session"
        h.chat.shownID = ConversationCache.id(server: server().address, profile: "default", session: "durable-session")
        h.gateway.canonical = true
        h.gateway.reply = ["status": "queued"]
        if connected { h.chat.attachForSubmissionTest() }
        return h
    }

    @Test("An offline message survives disk reload and is sent once on reattachment")
    func offlineToOnline() async throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let h = fixture(disk)
        let message = ChatMessage(isUser: true, text: "Offline prompt")
        #expect(h.chat.enqueueOutgoing(message, text: message.text, attachments: []))
        #expect(h.gateway.calls.isEmpty)
        let reopened = ConversationCache(directory: disk.directory)
        let waiting = try reopened.outgoingRecords()
        #expect(waiting.count == 1)
        #expect(waiting.first?.message.id == message.id)
        #expect(waiting.first?.message.delivery == .waiting)
        #expect(h.messages.first?.delivery == .waiting)

        h.connection.configureForOutboxTest(server(), connected: true)
        h.chat.attachForSubmissionTest()
        await h.settle()
        let submits = h.gateway.calls.filter { $0.method == "prompt.submit" }
        #expect(submits.count == 1)
        #expect(submits.first?.params["submission_id"] as? String == message.id.uuidString)
        #expect(submits.first?.params["session_id"] as? String == "rt")
        #expect(submits.first?.params["text"] as? String == message.text)
        #expect(h.messages.first(where: { $0.id == message.id })?.delivery == .accepted)
        h.chat.attachForSubmissionTest()
        await h.settle()
        let retried = h.gateway.calls.filter { $0.method == "prompt.submit" }
        #expect(retried.count == 1)
    }

    @Test("Busy composer sends keep their stable admission identity and are not steering hints")
    func busyComposerUsesDurablePrompt() async throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let h = fixture(disk, connected: true)
        h.chat.handleEvent(["type": "session.info", "session_id": "rt",
                            "payload": ["running": true, "execution_generation": 7]])
        h.gateway.reply = ["status": "started", "admission_id": "admission-1"]
        let message = ChatMessage(isUser: true, text: "A normal follow-up")
        #expect(h.chat.enqueueOutgoing(message, text: message.text, attachments: []))
        await h.settle()
        let calls = h.gateway.calls
        #expect(calls.map(\.method) == ["prompt.submit"])
        let params = try #require(calls.first?.params)
        #expect(params["submission_id"] as? String == message.id.uuidString)
        #expect(params["session_id"] as? String == "rt")
        #expect(params["text"] as? String == message.text)
        #expect(params["queued"] as? Bool == true)
        #expect(params["display_kind"] == nil)
        #expect(h.messages.first(where: { $0.id == message.id })?.delivery == .accepted)
    }

    @Test("Delivery captions are silent on successful and in-flight sends")
    func deliveryCaptions() {
        #expect(OutgoingDelivery.accepted.bubbleNotice == nil)
        #expect(OutgoingDelivery.sending.bubbleNotice == nil)
        #expect(OutgoingDelivery.waiting.bubbleNotice != nil)
        #expect(OutgoingDelivery.unconfirmed.bubbleNotice != nil)
        #expect(!OutgoingDelivery.accepted.isPending)
        #expect(OutgoingDelivery.unconfirmed.isPending)
    }

    @Test("A missing receipt remains unconfirmed and is never automatically resent")
    func lostReceipt() async throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let h = fixture(disk, connected: true)
        h.gateway.failure = HermesRPCError(code: -2, message: "lost reply")
        let message = ChatMessage(isUser: true, text: "Potentially irreversible action")
        #expect(h.chat.enqueueOutgoing(message, text: message.text, attachments: []))
        await h.settle()
        let saved = try disk.outgoingRecords()
        #expect(saved.first?.message.delivery == .unconfirmed)
        #expect(h.messages.first(where: { $0.id == message.id })?.delivery == .unconfirmed)
        h.gateway.failure = nil
        h.chat.attachForSubmissionTest()
        await h.settle()
        let submits = h.gateway.calls.filter { $0.method == "prompt.submit" }
        #expect(submits.count == 1)
    }

    @Test("Outbox scope includes the account, installation, profile and conversation")
    func outboxIsolation() throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let target = OutgoingTarget(server: server(), session: "a")
        var message = ChatMessage(isUser: true, text: "private")
        message.delivery = .waiting
        let image = ComposerAttachment(kind: .image, name: "private.png", data: Data([1, 2, 3]), thumbnail: nil)
        let record = OutgoingRecord(target: target, message: message, text: message.text,
                                    attachments: [OutgoingAttachment(image)], queuedOffline: true)
        try disk.saveOutgoing(record, new: true)
        let records = try disk.outgoingRecords()
        let restored = try #require(records.first)
        #expect(restored.canSend(to: target, explicit: false))
        #expect(restored.attachments.first?.data == image.data)
        for other in [OutgoingTarget(server: server(user: "other"), session: "a"),
                      OutgoingTarget(server: server(install: "different"), session: "a"),
                      OutgoingTarget(server: server(profile: "work"), session: "a"),
                      OutgoingTarget(server: server(), session: "b"),
                      OutgoingTarget(server: server(address: "https://other.example"), session: "a")] {
            #expect(!restored.canSend(to: other, explicit: true))
        }
        var uncertain = restored
        uncertain.message.delivery = .unconfirmed
        try disk.saveOutgoing(uncertain)
        let crashRecords = try disk.outgoingRecords()
        let afterCrash = try #require(crashRecords.first)
        #expect(!afterCrash.canSend(to: target, explicit: false))
        #expect(!afterCrash.canSend(to: target, explicit: true))
        try disk.removeOutgoing(message.id)
        let remaining = try disk.outgoingRecords()
        #expect(remaining.isEmpty)
    }

    @Test("Unknown install identity requires a new explicit send action")
    func unverifiedTarget() {
        let target = OutgoingTarget(server: server(install: nil), session: "a")
        var message = ChatMessage(isUser: true, text: "hello")
        message.delivery = .waiting
        let record = OutgoingRecord(target: target, message: message, text: message.text,
                                    attachments: [], queuedOffline: true)
        #expect(!record.canSend(to: target, explicit: false))
        #expect(record.canSend(to: target, explicit: true))
    }

    @Test("A matching historical message cannot confirm a pending local send")
    func matchingWordsAreNotReceipt() {
        var local = ChatMessage(isUser: true, text: "Same words")
        local.delivery = .waiting
        var remote = ChatMessage(isUser: true, text: local.text)
        remote.serverID = "row-23"
        let merged = ConversationMerge.merge(current: [local], incoming: [remote], streamingID: nil)
        #expect(merged.count == 2)
        let pending = merged.first { $0.id == local.id }
        #expect(pending?.serverID == nil)
        #expect(pending?.delivery == .waiting)
    }

    @Test("Only scoped exact persisted-turn evidence can reconcile a lost receipt")
    func exactReceipt() {
        let id = UUID()
        let event: [String: Any] = ["type": "message.complete", "session_id": "rt",
            "payload": ["persisted_turn": ["submission_id": id.uuidString, "user_row_id": 12, "row_ids": [12, 13]]]]
        #expect(HermesChat.persistedSubmissionID(event, session: "rt") == id)
        #expect(HermesChat.persistedSubmissionID(event, session: "other") == nil)
        let incomplete: [String: Any] = ["type": "message.complete", "session_id": "rt",
            "payload": ["persisted_turn": ["submission_id": id.uuidString, "user_row_id": 12, "row_ids": [13]]]]
        #expect(HermesChat.persistedSubmissionID(incomplete, session: "rt") == nil)
        #expect(!HermesChat.positiveSubmissionReceipt(["status": "rejected"]))
        #expect(!HermesChat.positiveSubmissionReceipt([:]))
        #expect(HermesChat.positiveSubmissionReceipt(["status": "queued"]))
        #expect(HermesChat.positiveSubmissionReceipt(["status": "started", "admission_id": "a"]))
        #expect(!HermesChat.positiveSubmissionReceipt(["status": "started"]))
        #expect(!HermesChat.positiveSubmissionReceipt(["status": "unknown", "admission_id": "a"]))
    }

    @Test("Changing sessions during an upload cannot send the next file or cleanup to the new session")
    func switchDuringUpload() async {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let h = fixture(disk, connected: true)
        h.gateway.holding = true
        h.gateway.reply = ["attached": true, "path": "/tmp/test-image.png"]
        let image = ComposerAttachment(kind: .image, name: "a.png", data: Data([1]), thumbnail: nil)
        let file = ComposerAttachment(kind: .file, name: "b.txt", data: Data([2]), thumbnail: nil)
        let task = Task { await h.chat.submit(text: "two files", attachments: [image, file]) }
        for _ in 0..<100 {
            if h.gateway.isHeld { break }
            await Task.yield()
        }
        #expect(h.gateway.isHeld)
        h.chat.runtimeID = "different-runtime"
        h.gateway.holding = false
        h.gateway.release()
        let sent = await task.value
        #expect(!sent)
        #expect(h.gateway.calls.map(\.method) == ["image.attach_bytes"])
        #expect(h.gateway.calls.first?.params["session_id"] as? String == "rt")
    }

    @Test("A stale approval tap cannot authorize a different replayed command")
    func staleApproval() async throws {
        let h = ChatHarness()
        let card = h.ask()
        let old = try #require(card.request)
        h.chat.handleServerRequest(["method": "approval", "id": old.envelopeID,
            "params": ["request_id": old.requestID, "command": "different command", "choices": ["once", "deny"]]])
        h.chat.answer(request: old, messageID: card.id, choice: "once")
        await h.settle()
        #expect(h.gateway.calls.isEmpty)
        #expect(h.messages.first?.request?.command == "different command")
    }

    @Test("HTTPS is the default and authentication redirects must keep the original origin")
    func transport() throws {
        let defaultURL = try HermesAddress.parse("192.168.1.10:8443")
        #expect(defaultURL.scheme == "https")
        let local = try HermesAddress.parse("http://192.168.1.10:8080")
        #expect(local.scheme == "http")
        let publicHTTP = try? HermesAddress.parse("http://example.org")
        #expect(publicHTTP == nil)
        let source = URL(string: "https://example.org/auth")!
        #expect(HermesOriginRedirectGuard.sameOrigin(source, URL(string: "https://example.org:443/login")!))
        #expect(!HermesOriginRedirectGuard.sameOrigin(source, URL(string: "http://example.org/login")!))
        #expect(!HermesOriginRedirectGuard.sameOrigin(source, URL(string: "https://other.example/login")!))
        #expect(!HermesOriginRedirectGuard.sameOrigin(source, URL(string: "https://example.org:8443/login")!))
    }

    @Test("Manual disconnect fences authentication and prevents foreground auto-reconnect")
    func manualDisconnect() async {
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server(), connected: true)
        let before = connection.authenticationGeneration
        connection.disconnect()
        #expect(connection.authenticationGeneration != before)
        #expect(connection.manuallyDisconnected)
        await connection.resumeIfNeeded()
        #expect(connection.state == .disconnected)
    }

    @Test("A draft in a conversation with no messages is persisted")
    func draftOnly() throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let key = "draft-only"
        let saved = disk.save(CachedConversation(messages: [], reading: nil, draft: "unsent draft", savedAt: Date()), id: key)
        #expect(saved)
        #expect(disk.load(key)?.draft == "unsent draft")
    }
}


@Suite("Pending recovery and local ownership")
@MainActor
struct PendingRecoveryTests {
    private func server(_ user: String = "alice", install: String? = "installation-a",
                        profile: String = "default") -> StoredHermesServer {
        StoredHermesServer(address: "https://hermes.example", username: user, password: "",
                           installID: install, version: "0.21.4", profile: profile)
    }
    private func disk() -> ConversationCache {
        ConversationCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-recovery-\(UUID().uuidString)", isDirectory: true))
    }
    private func record(_ target: OutgoingTarget, state: OutgoingDelivery = .waiting) -> OutgoingRecord {
        var message = ChatMessage(isUser: true, text: "private message")
        message.delivery = state
        return OutgoingRecord(target: target, message: message, text: message.text,
            attachments: [OutgoingAttachment(ComposerAttachment(kind: .file, name: "original.txt", data: Data([1, 2, 3]), thumbnail: nil))],
            queuedOffline: true)
    }

    @Test("Local caches are isolated by account and installation; no legacy attribution")
    func ownedCache() throws {
        let cache = disk()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let key = ConversationCache.id(server: server().address, profile: "default", session: "a")
        let alice = ConversationOwner(server())
        let bob = ConversationOwner(server("bob"))
        let replacement = ConversationOwner(server(install: "installation-b"))
        let local = CachedConversation(messages: [], reading: nil, draft: "Alice's draft", savedAt: Date())
        #expect(cache.save(local, id: key))
        #expect(cache.load(key, owner: alice) == nil)
        #expect(cache.save(local, id: key, owner: alice))
        #expect(cache.load(key, owner: bob) == nil)
        #expect(cache.load(key, owner: replacement) == nil)
        #expect(cache.load(key, owner: alice)?.draft == "Alice's draft")
    }

    @Test("Unverified installation is recovery-only after identity is learned")
    func recoveryIsNotAuthority() {
        let old = OutgoingTarget(server: server(install: nil), session: "original")
        #expect(old.sessionKey == "original")
        #expect(old.permitsRecovery(for: server()))
        #expect(!old.matchesOriginalProfile(server()))
        #expect(!old.permitsRecovery(for: server("bob")))
        let verified = OutgoingTarget(server: server(), session: "original")
        #expect(!verified.permitsRecovery(for: server(install: "installation-b")))
        #expect(verified.permitsRecovery(for: server(profile: "work")))
        #expect(!verified.matchesOriginalProfile(server(profile: "work")))
    }

    @Test("Orphaned records can be exported exactly without opening or submitting a chat")
    func recoveryExport() throws {
        let cache = disk()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server(), connected: false)
        let h = ChatHarness(cache: cache, connection: connection)
        let wanted = record(OutgoingTarget(server: server(profile: "work"), session: "gone"), state: .unconfirmed)
        let foreign = record(OutgoingTarget(server: server("bob"), session: "gone"))
        try cache.saveOutgoing(wanted, new: true)
        try cache.saveOutgoing(foreign, new: true)
        let summaries = try h.chat.pendingOutgoing()
        #expect(summaries.map(\.id) == [wanted.message.id])
        let summary = try #require(summaries.first)
        #expect(!h.chat.canOpenOutgoing(summary))
        let exported = try h.chat.exportOutgoing(summary)
        let recovered = try JSONDecoder().decode(OutgoingRecord.self, from: exported)
        #expect(recovered.text == wanted.text)
        #expect(recovered.attachments.first?.data == wanted.attachments.first?.data)
        #expect(h.gateway.calls.isEmpty)
    }

    @Test("Deletion confirmation cannot silently escalate from waiting to uncertain")
    func confirmationIsStateBound() throws {
        let cache = disk()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server(), connected: false)
        let h = ChatHarness(cache: cache, connection: connection)
        var waiting = record(OutgoingTarget(server: server(), session: "a"))
        try cache.saveOutgoing(waiting, new: true)
        let summaries = try h.chat.pendingOutgoing()
        let summary = try #require(summaries.first)
        waiting.message.delivery = .unconfirmed
        try cache.saveOutgoing(waiting)
        var refused = false
        do { try h.chat.discardRecoveredOutgoing(summary) } catch { refused = true }
        #expect(refused)
        let remaining = try cache.outgoingRecords()
        #expect(remaining.first?.message.delivery == .unconfirmed)
        let current = try h.chat.pendingOutgoing()
        let confirmed = try #require(current.first)
        try h.chat.discardRecoveredOutgoing(confirmed)
        let after = try cache.outgoingRecords()
        #expect(after.isEmpty)
        #expect(h.gateway.calls.isEmpty)
    }

    @Test("Destructive session mutation refuses pending messages before calling the host")
    func pendingBlocksDelete() throws {
        let cache = disk()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server(), connected: false)
        let h = ChatHarness(cache: cache, connection: connection)
        try cache.saveOutgoing(record(OutgoingTarget(server: server(), session: "a")), new: true)
        h.chat.deleteSession("a")
        #expect(h.chat.pendingSessions.isEmpty)
        #expect(h.chat.sessionNotice?.contains("pending messages") == true)
        #expect(h.gateway.calls.isEmpty)
    }
}


@Suite("Bounded transport and queue scans")
@MainActor
struct TransportBudgetTests {
    private func stream(_ count: Int) -> AsyncStream<UInt8> {
        AsyncStream { continuation in
            for _ in 0..<count { continuation.yield(65) }
            continuation.finish()
        }
    }

    @Test("Exact byte limit succeeds with unknown Content-Length")
    func exactLimit() async throws {
        let data = try await HermesResponseBudget.collect(stream(4), expectedLength: -1, limit: 4)
        #expect(data == Data([65, 65, 65, 65]))
    }

    @Test("Unknown or understated length cannot bypass the actual byte limit", arguments: [Int64(-1), 1])
    func oversizedBody(expected: Int64) async {
        var refused = false
        do { _ = try await HermesResponseBudget.collect(stream(5), expectedLength: expected, limit: 4) }
        catch HermesResponseBudget.LimitError.tooLarge { refused = true }
        catch {}
        #expect(refused)
    }

    @Test("Oversized declared length is rejected before receiving content")
    func oversizedHeader() async {
        var refused = false
        do { _ = try await HermesResponseBudget.collect(stream(0), expectedLength: 5, limit: 4) }
        catch HermesResponseBudget.LimitError.tooLarge { refused = true }
        catch {}
        #expect(refused)
    }

    @Test("Control and attachment paths have different bounded budgets")
    func limits() {
        #expect(HermesResponseBudget.limit(for: "api/auth/me") == HermesResponseBudget.control)
        #expect(HermesResponseBudget.limit(for: "api/fs/read-data-url") == HermesResponseBudget.attachment)
        #expect(HermesResponseBudget.limit(for: "api/sessions") == HermesResponseBudget.ordinary)
    }

    @Test("Index order and selected record preserve original bytes without loading unrelated attachments")
    func queueIndex() throws {
        let cache = ConversationCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-index-\(UUID().uuidString)", isDirectory: true))
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let server = StoredHermesServer(address: "https://hermes.example", username: "test", password: "",
            installID: "verified", version: "0.21.4", profile: "default")
        let attachment = ComposerAttachment(kind: .file, name: "original.txt", data: Data([1, 2, 3]), thumbnail: nil)
        var first = ChatMessage(isUser: true, text: "first")
        first.delivery = .waiting
        first.sentAt = Date(timeIntervalSince1970: 1)
        var second = ChatMessage(isUser: true, text: "second")
        second.delivery = .unconfirmed
        second.sentAt = Date(timeIntervalSince1970: 2)
        let a = OutgoingRecord(target: OutgoingTarget(server: server, session: "a"), message: first,
                               text: first.text, attachments: [OutgoingAttachment(attachment)], queuedOffline: true)
        let b = OutgoingRecord(target: OutgoingTarget(server: server, session: "b"), message: second,
                               text: second.text, attachments: [], queuedOffline: true)
        try cache.saveOutgoing(b, new: true)
        try cache.saveOutgoing(a, new: true)
        let entries = try cache.outgoingIndex()
        #expect(entries.map(\.id) == [first.id, second.id])
        #expect(entries.first?.attachments.first?.name == "original.txt")
        let recovered = try cache.readOutgoing(first.id)
        #expect(recovered.attachments.first?.data == attachment.data)
        #expect(recovered.target == a.target)
    }
}


@Suite("Attachment resource budgets")
@MainActor
struct AttachmentResourceTests {
    @Test("Local file reader enforces exact limits and refuses directories")
    func boundedFileReader() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("test.bin")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: file)
        let loaded = try AttachmentImportBudget.read(file, limit: 4)
        #expect(loaded == bytes)
        #expect((try? AttachmentImportBudget.read(file, limit: 3)) == nil)
        #expect((try? AttachmentImportBudget.read(directory, limit: 4)) == nil)
    }

    @Test("Attachment admission bounds count, total and single-file size")
    func attachmentAdmission() {
        let limit = AttachmentImportBudget.totalLimit
        #expect(AttachmentImportBudget.permits(existingCount: 0, existingBytes: 0, additionalBytes: 8_000_000))
        #expect(!AttachmentImportBudget.permits(existingCount: 0, existingBytes: 0, additionalBytes: 8_000_001))
        #expect(!AttachmentImportBudget.permits(existingCount: 12, existingBytes: 0, additionalBytes: 1))
        #expect(AttachmentImportBudget.permits(existingCount: 6, existingBytes: limit - 1, additionalBytes: 1))
        #expect(!AttachmentImportBudget.permits(existingCount: 6, existingBytes: limit, additionalBytes: 1))
    }

    @Test("Image dimensions reject decompression bombs and arithmetic overflow")
    func imageDimensions() {
        #expect(AttachmentImages.safeDimensions(width: 8064, height: 6048))
        #expect(!AttachmentImages.safeDimensions(width: 100_001, height: 100_001))
        #expect(!AttachmentImages.safeDimensions(width: Int.max, height: Int.max))
        #expect(!AttachmentImages.safeDimensions(width: 0, height: 1))
        #expect(!AttachmentImages.safeDimensions(width: 1, height: 0))
    }
}


@Suite("Independent permission history")
@MainActor
struct PermissionHistoryRetentionTests {
    @Test("An evicted request remains readable and settles by exact card")
    func retainedRequest() {
        let p = PresenceStore(persistHistory: false)
        let card = UUID()
        let id = p.log(.approval, title: "Command", summary: "Review", complete: false,
                       envelope: "same", requestCardID: card)
        for n in 0..<310 { p.log(.task, title: "Work", summary: String(n)) }
        #expect(p.activity(id) == nil)
        #expect(p.requestHistoryEntry(id)?.complete == false)
        p.settleRequest(envelope: "same", outcome: "Denied", cardID: card)
        #expect(p.requestHistory.first?.id == id)
        #expect(p.requestHistoryEntry(id)?.outcome == "Denied")
    }

    @Test("A reused envelope cannot settle another local card")
    func exactCard() {
        let p = PresenceStore(persistHistory: false)
        let a = UUID(), b = UUID()
        let first = p.log(.approval, title: "First", summary: "", complete: false,
                          envelope: "reused", requestCardID: a, conversation: "one")
        let second = p.log(.approval, title: "Second", summary: "", complete: false,
                           envelope: "reused", requestCardID: b, conversation: "two")
        #expect(p.requestEntry(envelope: "reused") == nil)
        p.settleRequest(envelope: "reused", outcome: "Allowed once", cardID: a)
        #expect(p.requestHistoryEntry(first)?.outcome == "Allowed once")
        #expect(p.requestHistoryEntry(second)?.complete == false)
        p.settleRequest(envelope: "reused", outcome: "Denied", cardID: UUID())
        #expect(p.requestHistoryEntry(second)?.outcome == nil)
    }

    @Test("Clear history removes finalized permission observations without dropping open requests")
    func clearHistory() {
        let p = PresenceStore(persistHistory: false)
        let closed = p.log(.approval, title: "Done", summary: "", outcome: "Denied")
        let open = p.log(.approval, title: "Waiting", summary: "", complete: false)
        p.activities = []
        p.clearHistory()
        #expect(p.requestHistoryEntry(closed) == nil)
        #expect(p.requestHistoryEntry(open)?.complete == false)
    }

    @Test("Migration deduplicates by local observation ID and independently bounds history")
    func migrationAndBound() {
        let old = ProfileActivity(kind: .approval, title: "Command", summary: "Old")
        var updated = old
        updated.outcome = "Denied"
        let merged = PresenceStore.mergeRequestRecords([old], with: [updated])
        #expect(merged.count == 1)
        #expect(merged.first?.outcome == "Denied")
        let records = (0..<1005).map { n in
            ProfileActivity(kind: .approval, title: "Command", summary: String(n),
                            date: Date(timeIntervalSince1970: Double(n)))
        }
        let bounded = PresenceStore.mergeRequestRecords(records, with: [])
        #expect(bounded.count == PresenceStore.requestHistoryLimit)
        #expect(bounded.first?.summary == "1004")
    }
}


@Suite("Parked approval navigation hints")
@MainActor
struct ParkedApprovalBookTests {
    private func target(session: String = "original", profile: String = "default") -> OutgoingTarget {
        let server = StoredHermesServer(address: "https://hermes.example", username: "test", password: "",
            installID: "verified", version: "0.21.4", profile: profile)
        return OutgoingTarget(server: server, session: session)
    }

    private func request(session: String = "runtime-a", generation: Int = 7) -> [String: Any] {
        ["method": "approval", "id": "envelope", "params": [
            "session_id": session, "request_id": "prompt", "execution_generation": generation,
            "description": "Review this operation"]]
    }

    @Test("Exact parked server frames deduplicate; foreign and malformed frames do not create notices")
    func scopedRequest() {
        var book = ParkedApprovalBook()
        let scope = target(), authority = UUID()
        book.receiveRequest(request(session: "foreign"), target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        #expect(book.notices.isEmpty)
        book.receiveRequest(request(), target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        book.receiveRequest(request(), target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        #expect(book.notices.count == 1)
        #expect(book.notices.first?.state == .waiting)
        #expect(book.notices.first?.target == scope)
    }

    @Test("Exact broadcast settlement is not a decision, and stale generations cannot clear a newer wait")
    func settlementFence() {
        var book = ParkedApprovalBook()
        let scope = target(), authority = UUID()
        book.receiveRequest(request(), target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        func settled(_ session: String, _ generation: Int) -> [String: Any] {
            ["type": "approval.settled", "session_id": session, "payload": [
                "prompt_id": "prompt", "execution_generation": generation]]
        }
        book.receiveEvent(settled("runtime-a", 6), target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        book.receiveEvent(settled("foreign", 7), target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        #expect(book.notices.first?.state == .waiting)
        book.receiveEvent(settled("runtime-a", 7), target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        book.receiveRequest(request(), target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        #expect(book.notices.count == 1)
        #expect(book.notices.first?.state == .settled)
    }

    @Test("Socket loss downgrades only its own conversation")
    func lostSocket() {
        var book = ParkedApprovalBook()
        let a = target(), b = target(session: "another"), authority = UUID()
        book.receiveRequest(request(), target: a, runtime: "runtime-a", authority: authority, canonical: true)
        book.receiveRequest(request(), target: b, runtime: "runtime-a", authority: authority, canonical: true)
        book.loseSocket(conversation: a.conversation)
        #expect(book.notices.first(where: { $0.target == a })?.state == .unconfirmed)
        #expect(book.notices.first(where: { $0.target == b })?.state == .waiting)
        book.remove(conversation: a.conversation)
        #expect(book.notices.count == 1)
    }

    @Test("Canonical prompt broadcasts require scope and legacy unscoped requests are only hints")
    func broadcastAndLegacy() {
        var book = ParkedApprovalBook()
        let scope = target(), authority = UUID()
        let frame: [String: Any] = ["method": "approval", "id": "legacy", "params": ["description": "Review"]]
        book.receiveRequest(frame, target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        #expect(book.notices.isEmpty)
        book.receiveRequest(frame, target: scope, runtime: "runtime-a", authority: authority, canonical: false)
        #expect(book.notices.first?.state == .unconfirmed)
        let event: [String: Any] = ["type": "approval.request", "session_id": "runtime-a", "payload": [
            "kind": "approval", "prompt_id": "new", "execution_generation": 8]]
        book.receiveEvent(event, target: scope, runtime: "runtime-a", authority: authority, canonical: true)
        #expect(book.notices.last?.state == .waiting)
        #expect(book.notices.last?.promptID == "new")
    }
}


@MainActor
@Suite("Unsent composer attachment drafts")
struct ComposerAttachmentDraftTests {
    private func server(user: String = "alice", install: String? = "install-a",
                        profile: String = "default", address: String = "https://hermes.example") -> StoredHermesServer {
        StoredHermesServer(address: address, username: user, password: "",
                           installID: install, version: "0.21.4", profile: profile)
    }

    private func scope(_ server: StoredHermesServer, session: String = "a") throws -> ComposerDraftScope {
        try #require(ComposerDraftScope(server: server, conversation: ConversationCache.id(
            server: server.address, profile: server.profileName, session: session)))
    }

    private func cache() -> ConversationCache {
        ConversationCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("composer-drafts-\(UUID().uuidString)", isDirectory: true))
    }

    @Test("Drafts do not cross conversation, account, profile, server or installation")
    func isolation() throws {
        var drafts = ComposerAttachmentDrafts()
        let original = try scope(server())
        let item = ComposerAttachment.paste("keep this")
        let initialDraftAccepted = drafts.replace([item], in: original)
        #expect(initialDraftAccepted)
        let others = try [scope(server(), session: "b"), scope(server(user: "bob")),
                          scope(server(install: "install-b")), scope(server(profile: "work")),
                          scope(server(address: "https://other.example"))]
        for other in others { #expect(drafts.items(in: other).isEmpty) }
        #expect(drafts.items(in: original) == [item])
        drafts.removeAll()
        #expect(drafts.items(in: original).isEmpty)
    }

    @Test("Shared capacity refuses new items without evicting an existing draft")
    func budget() throws {
        var drafts = ComposerAttachmentDrafts()
        let a = try scope(server())
        let b = try scope(server(), session: "b")
        let bytes = Data(repeating: 1, count: AttachmentImportBudget.fileLimit)
        let full = (0..<6).map { ComposerAttachment(kind: .file, name: "file-\($0)", data: bytes, thumbnail: nil) }
        let extra = ComposerAttachment.paste("other")
        let fullDraftAccepted = drafts.replace(full, in: a)
        #expect(fullDraftAccepted)
        let overBudgetDraftAccepted = drafts.replace([extra], in: b)
        #expect(!overBudgetDraftAccepted)
        #expect(drafts.items(in: a) == full)
        #expect(drafts.items(in: b).isEmpty)
        drafts.remove(a)
        let replacementDraftAccepted = drafts.replace([extra], in: b)
        #expect(replacementDraftAccepted)
        #expect(drafts.items(in: b) == [extra])
        let small = (0..<12).map { ComposerAttachment.paste("item \($0)") }
        let c = try scope(server(), session: "c")
        let smallDraftAccepted = drafts.replace(small, in: a)
        #expect(smallDraftAccepted)
        let secondSmallDraftAccepted = drafts.replace(small, in: c)
        #expect(!secondSmallDraftAccepted)
        let oversizedDraftAccepted = drafts.replace(small + [extra], in: a)
        #expect(!oversizedDraftAccepted)
        #expect(drafts.items(in: a) == small)
    }

    @Test("Switching and returning restores bytes but rejects the old composer handle")
    func conversationSwitch() throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let connection = HermesConnection(loadSavedServer: false)
        let record = server()
        connection.configureForOutboxTest(record, connected: false)
        let h = ChatHarness(cache: disk, connection: connection)
        let a = ConversationCache.id(server: record.address, profile: record.profileName, session: "a")
        let b = ConversationCache.id(server: record.address, profile: record.profileName, session: "b")
        h.chat.switchForLayoutTest(to: a)
        let old = try #require(h.chat.draftAttachmentHandle)
        let first = ComposerAttachment.paste("A")
        #expect(h.chat.replaceDraftAttachments([first], for: old))
        h.chat.switchForLayoutTest(to: b)
        let second = try #require(h.chat.draftAttachmentHandle)
        let other = ComposerAttachment.paste("B")
        #expect(h.chat.draftAttachments(for: second).isEmpty)
        #expect(!h.chat.replaceDraftAttachments([other], for: old))
        #expect(h.chat.replaceDraftAttachments([other], for: second))
        h.chat.switchForLayoutTest(to: a)
        let reopened = try #require(h.chat.draftAttachmentHandle)
        #expect(reopened != old)
        #expect(!h.chat.replaceDraftAttachments([], for: old))
        #expect(h.chat.draftAttachments(for: reopened) == [first])

        // Change the selected profile before the chat replacement callback:
        // the old handle must immediately stop reading and writing.
        connection.configureForOutboxTest(server(profile: "work"), connected: false)
        #expect(h.chat.draftAttachmentHandle == nil)
        #expect(!h.chat.replaceDraftAttachments([other], for: reopened))
        connection.configureForOutboxTest(record, connected: false)
        #expect(h.chat.draftAttachments(for: reopened) == [first])
        h.chat.resetServerIdentity()
        h.chat.switchForLayoutTest(to: a)
        #expect(h.chat.draftAttachments(for: h.chat.draftAttachmentHandle).isEmpty)
    }

    @Test("Durable outbox refusal keeps bytes; successful admission clears only the submitted draft")
    func outboxAdmission() throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let record = server()
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(record, connected: false)
        let h = ChatHarness(cache: disk, connection: connection)
        h.chat.storedKey = "a"
        h.chat.shownID = ConversationCache.id(server: record.address, profile: record.profileName, session: "a")
        let handle = try #require(h.chat.draftAttachmentHandle)
        let item = ComposerAttachment.paste("attachment-only")
        #expect(h.chat.replaceDraftAttachments([item], for: handle))
        let secondConversation = ConversationCache.id(server: record.address, profile: record.profileName, session: "b")
        h.chat.shownID = secondConversation
        let otherHandle = try #require(h.chat.draftAttachmentHandle)
        let other = ComposerAttachment.paste("keep the other draft")
        #expect(h.chat.replaceDraftAttachments([other], for: otherHandle))
        h.chat.shownID = ConversationCache.id(server: record.address, profile: record.profileName, session: "a")
        var message = ChatMessage(isUser: true, text: "")
        message.attachments = [item.shown]
        // A regular file where the outbox directory should be forces a real
        // filesystem admission failure without changing the production cache.
        try FileManager.default.createDirectory(at: disk.directory, withIntermediateDirectories: true)
        let blocked = disk.directory.appendingPathComponent("outbox-v1")
        try Data([1]).write(to: blocked)
        #expect(!h.chat.enqueueComposerDraft(message, text: "", attachments: [item], handle: handle))
        #expect(h.chat.draftAttachments(for: handle) == [item])
        try FileManager.default.removeItem(at: blocked)
        #expect(h.chat.enqueueComposerDraft(message, text: "", attachments: [item], handle: handle))
        #expect(h.chat.draftAttachments(for: handle).isEmpty)
        let saved = try disk.readOutgoing(message.id)
        #expect(saved.attachments.first?.data == item.data)
        #expect(h.gateway.calls.isEmpty)
        h.chat.shownID = secondConversation
        #expect(h.chat.draftAttachments(for: otherHandle) == [other])
    }
}


@Suite("Settings navigation foundation")
struct CocoSettingsFoundationTests {
    @Test("Every supported destination has exactly one canonical place in the settings hierarchy")
    func routeCoverage() {
        let root = CocoSettingsRoute.rootGroups.flatMap { $0 }
        let children = CocoSettingsRoute.agentChildren
        let all = root + children
        #expect(Set(all).count == all.count)
        #expect(Set(all) == Set(CocoSettingsRoute.allCases))
        #expect(CocoSettingsRoute.rootGroups.allSatisfy { !$0.isEmpty })
        #expect(root.contains(.agent))
        #expect(!root.contains(.skills))
        #expect(!root.contains(.tools))
        #expect(!all.contains { $0.rawValue == "Wallet" })
    }

    @Test("Unsupported settings are not confused with connection or authorization failures")
    func availabilityStatus() {
        for status in [404, 405, 501] {
            #expect(CocoSettingsReadStatus.failure(httpStatus: status) == .unsupported)
        }
        for status in [401, 403, 409, 429, 500, 503] {
            #expect(CocoSettingsReadStatus.failure(httpStatus: status) == .failed)
        }
        #expect(CocoSettingsReadStatus.disconnected != .unsupported)
        #expect(CocoSettingsReadStatus.empty != .failed)
    }
}


@Suite("Settings provider and profile inventory")
struct CocoProviderInventoryTests {
    @Test("Only advertised non-channel provider secrets are editable")
    func providerKeys() throws {
        let rows: [String: Any] = [
            "TEST_API_KEY": ["provider": "test", "provider_label": "Test", "is_password": true, "is_set": true, "redacted_value": "never-display"],
            "BOT_TOKEN": ["provider": "test", "is_password": true, "is_set": true, "channel_managed": true],
            "CUSTOM_SECRET": ["provider": "test", "is_password": true, "is_set": true, "custom": true],
            "BASE_URL": ["provider": "test", "is_password": false, "is_set": true],
            "UNCLASSIFIED": ["is_password": true, "is_set": true],
            "BAD/PATH": ["provider": "test", "is_password": true, "is_set": true]
        ]
        let keys = try #require(CocoProviderKey.inventory(from: rows))
        #expect(keys == [CocoProviderKey(id: "TEST_API_KEY", provider: "Test", isSet: true)])
    }

    @Test("Reject blank, multiline and common redacted key inputs")
    func secretInput() {
        #expect(CocoProviderKey.validSecret("example-secret"))
        for value in ["", " ", " padded", "two\nlines", "****abcd", "••••abcd", "a\0b"] {
            #expect(!CocoProviderKey.validSecret(value))
        }
    }

    @Test("Profile lists deduplicate names and distinguish malformed payloads")
    func profileInventory() {
        #expect(CocoProfileInventory.names(from: ["profiles": [["name": "default"], ["name": "work"], ["name": "work"]]]) == ["default", "work"])
        #expect(CocoProfileInventory.names(from: ["profiles": [String]()]) == [])
        #expect(CocoProfileInventory.names(from: ["wrong": [] as [String]]) == nil)
    }
}


@Suite("Profile creation and provider authorization")
struct CocoProviderAuthorizationTests {
    @Test("Fresh creation does not opt into credential or channel copying")
    func freshProfile() {
        #expect(CocoProfileInventory.newName(" My-Agent ") == "my-agent")
        for invalid in ["default", "", "../a", "foo/bar", "a b"] { #expect(CocoProfileInventory.newName(invalid) == nil) }
        let body = CocoProfileInventory.creationBody(name: "work")
        for flag in ["clone_from_default", "clone_all", "clone_channels", "mirror_credentials", "share_auth"] {
            #expect(body[flag] as? Bool == false)
        }
    }

    @Test("Only supported owned sign-ins can be changed")
    func accounts() throws {
        let rows: [[String: Any]] = [
            ["id": "device", "name": "Device", "flow": "device_code", "disconnectable": true, "status": ["logged_in": false]],
            ["id": "owned", "name": "Owned", "flow": "device_code", "disconnectable": true, "status": ["logged_in": true]],
            ["id": "inherited", "name": "Inherited", "flow": "device_code", "disconnectable": true, "status": ["logged_in": true, "inherited": true]],
            ["id": "external", "name": "External", "flow": "external", "disconnectable": true, "status": ["logged_in": false]],
            ["id": "env", "name": "Key", "flow": "device_code", "disconnectable": true, "status": ["logged_in": true, "source": "env_var"] as [String: Any]]
        ]
        let accounts = try #require(CocoOAuthAccount.inventory(from: ["providers": rows]))
        #expect(accounts.filter(\.canStart).map(\.id) == ["device"])
        #expect(accounts.filter(\.canDisconnect).map(\.id) == ["owned"])
    }

    @Test("Authorization replies require safe URLs, matching flows and bounded timing")
    func sessions() {
        let good: [String: Any] = ["session_id": "session-1", "flow": "device_code", "verification_url": "https://example.com/device",
                                    "user_code": "TEST", "expires_in": 600, "poll_interval": 5]
        #expect(CocoOAuthSession.parse(good, expectedFlow: "device_code") != nil)
        #expect(CocoOAuthSession.parse(good, expectedFlow: "pkce") == nil)
        for url in ["http://example.com", "https://u:p@example.com", "file:///tmp/test"] {
            var bad = good; bad["verification_url"] = url
            #expect(CocoOAuthSession.parse(bad, expectedFlow: "device_code")?.canAuthorize == false)
        }
        var bad = good; bad["session_id"] = "../session"
        #expect(CocoOAuthSession.parse(bad, expectedFlow: "device_code") == nil)
        bad = good; bad["expires_in"] = 99999
        #expect(CocoOAuthSession.parse(bad, expectedFlow: "device_code") == nil)
    }
}

@Suite("Provider authorization")
struct CocoOAuthSettingsTests {
    @Test("Only supported owned sign-ins permit the corresponding action")
    func accountActions() throws {
        let payload: [String: Any] = ["providers": [
            ["id": "device", "name": "Device", "flow": "device_code", "disconnectable": true, "status": ["logged_in": false]],
            ["id": "pkce", "name": "PKCE", "flow": "pkce", "disconnectable": true, "split_sign_out": true, "status": ["logged_in": true]],
            ["id": "inherited", "name": "Inherited", "flow": "pkce", "disconnectable": true, "status": ["logged_in": true, "inherited": true]],
            ["id": "env", "name": "Key", "flow": "pkce", "disconnectable": true, "status": ["logged_in": true, "source": "env_var"] as [String: Any]],
            ["id": "external", "name": "External", "flow": "external", "disconnectable": false, "status": ["logged_in": false]],
            ["id": "../unsafe", "name": "Bad", "flow": "pkce", "status": ["logged_in": false]]
        ] as [[String: Any]]]
        let rows = try #require(CocoOAuthAccount.inventory(from: payload))
        #expect(rows.filter(\.canStart).map(\.id) == ["device"])
        #expect(rows.filter(\.canDisconnect).map(\.id) == ["pkce"])
        #expect(rows.count == 5)
    }

    @Test("Authorization links require HTTPS with a host and no embedded credentials")
    func authorizationLinks() {
        #expect(CocoOAuthSession.authorizationURL("https://example.com/authorize?state=test") != nil)
        for link in ["http://example.com", "https://user:pass@example.com", "file:///tmp/file", "https://", "javascript:alert(1)"] {
            #expect(CocoOAuthSession.authorizationURL(link) == nil)
        }
    }

    @Test("Device sessions preserve cancellation identity when authorization fields are incomplete")
    func sessionParsing() throws {
        let now = Date(timeIntervalSince1970: 100)
        let payload: [String: Any] = ["session_id": "abc-123", "flow": "device_code", "verification_url": "https://example.com/device",
                                      "user_code": "ABCD", "expires_in": 300, "poll_interval": 5]
        let session = try #require(CocoOAuthSession.parse(payload, expectedFlow: "device_code", now: now))
        #expect(session.canAuthorize)
        #expect(session.expiresAt == now.addingTimeInterval(300))
        #expect(session.pollInterval == 5)
        #expect(CocoOAuthSession.parse(payload, expectedFlow: "pkce", now: now) == nil)
        var unsafe = payload
        unsafe["verification_url"] = "http://example.com"
        #expect(CocoOAuthSession.parse(unsafe, expectedFlow: "device_code", now: now)?.canAuthorize == false)
        unsafe["session_id"] = "../bad"
        #expect(CocoOAuthSession.parse(unsafe, expectedFlow: "device_code", now: now) == nil)
    }
}


@Suite("Profile configuration cloning and display identity")
struct CocoProfileCloneTests {
    @Test("Configuration clone requests never opt into full history or channel copying")
    func cloningBody() {
        let body = CocoProfileInventory.creationBody(name: "work-copy", cloneFrom: "work")
        #expect(body["clone_from"] as? String == "work")
        for flag in ["clone_from_default", "clone_all", "clone_channels", "mirror_credentials", "share_auth"] {
            #expect(body[flag] as? Bool == false)
        }
        #expect(CocoProfileInventory.creationBody(name: "fresh")["clone_from"] == nil)
    }

    @Test("Clone sources must be in the actual host inventory")
    func sourceValidation() {
        #expect(CocoProfileInventory.cloneSource("default", in: ["default"]))
        #expect(CocoProfileInventory.cloneSource("work", in: ["work"]))
        #expect(!CocoProfileInventory.cloneSource("missing", in: ["work"]))
        #expect(!CocoProfileInventory.cloneSource("../bad", in: ["../bad"]))
    }

    @Test("Default display rename is distinct from canonical profile identity")
    func displayName() {
        let object: [String: Any] = ["profiles": [["name": "default", "display_name": "Home"], ["name": "other", "display_name": "Other"]]]
        #expect(CocoProfileInventory.defaultDisplayName(from: object) == "Home")
        #expect(CocoProfileInventory.names(from: object) == ["default", "other"])
        #expect(CocoProfileInventory.defaultDisplayName(from: ["profiles": ["default"]]) == nil)
        #expect(CocoProfileInventory.validDisplayName(" My agent ") == "My agent")
        #expect(CocoProfileInventory.validDisplayName("a\nb") == nil)
        #expect(CocoProfileInventory.validDisplayName(String(repeating: "a", count: 65)) == nil)
    }
}


@Suite("Custom model endpoints")
struct CocoCustomEndpointTests {
    @Test("Endpoint inventory ignores credential previews and rejects ambiguous rows")
    func inventory() throws {
        let row: [String: Any] = ["id": "test", "name": "Test", "base_url": "https://example.com/v1",
                                 "model": "m", "api_mode": "", "discover_models": true,
                                 "has_api_key": true, "is_current": false, "source": "providers",
                                 "api_key_preview": "do-not-use"]
        let rows = try #require(CocoCustomEndpoint.inventory(["endpoints": [row]]))
        #expect(rows.count == 1)
        #expect(rows[0].hasKey)
        #expect(rows[0].editable)
        #expect(CocoCustomEndpoint.inventory(["endpoints": [row, row]]) == nil)
        #expect(CocoCustomEndpoint.inventory(["wrong": [] as [String]]) == nil)
    }

    @Test("Endpoint URL validation rejects embedded secrets and unsupported schemes")
    func urls() {
        #expect(CocoCustomEndpoint.endpointURL("https://example.com/v1/") == "https://example.com/v1")
        #expect(CocoCustomEndpoint.endpointURL("http://127.0.0.1:11434/v1") != nil)
        for value in ["file:///tmp/x", "https://u:p@example.com", "https://example.com?token=x", "https://example.com#fragment", "https://"] {
            #expect(CocoCustomEndpoint.endpointURL(value) == nil)
        }
    }

    @Test("Save preserves an omitted credential and never selects a default implicitly")
    func payload() throws {
        let original = CocoCustomEndpoint(id: "test", name: "Test", baseURL: "https://example.com/v1",
                                          model: "m", mode: "", discovers: true, hasKey: true,
                                          isCurrent: false, source: "providers")
        let body = try #require(CocoCustomEndpoint.payload(id: "test", name: "Test",
            url: original.baseURL, model: "m", mode: "", discovers: true, secret: "", original: original))
        #expect(body["api_key"] == nil)
        #expect(body["make_default"] as? Bool == false)
        #expect(original.matches(body, prior: original))
        #expect(CocoCustomEndpoint.payload(id: "test", name: "Test", url: "https://different.example/v1",
            model: "m", mode: "", discovers: true, secret: "", original: original) == nil)
        #expect(CocoCustomEndpoint.payload(id: "new", name: "Test", url: "http://example.com/v1",
            model: "m", mode: "", discovers: true, secret: "test-key", original: nil) == nil)
    }
}


@Suite("Auxiliary model settings")
struct CocoAuxiliaryModelTests {
    private func task(_ id: String = "vision", baseURL: String = "") -> CocoAuxiliaryTask {
        CocoAuxiliaryTask(id: id, label: "Vision", hint: "", provider: "auto", model: "",
                          baseURL: baseURL, effort: nil, inheritedFrom: nil, effectiveProvider: nil, effectiveModel: nil)
    }

    @Test("Single task assignment never sends bulk or reset targets")
    func singleTask() throws {
        for id in ["", "__reset__", "../bad", "UPPER"] {
            #expect(task(id).assignment(provider: "auto", model: "", effortSelection: "keep", catalog: [], profile: "default") == nil)
        }
        let body = try #require(task().assignment(provider: "auto", model: "", effortSelection: "keep", catalog: [], profile: "work"))
        #expect(body["scope"] as? String == "auxiliary")
        #expect(body["task"] as? String == "vision")
        #expect(body["profile"] as? String == "work")
        #expect(body["reasoning_effort"] == nil)
        #expect(body["confirm_expensive_model"] as? Bool == false)
        #expect(task("vision", baseURL: "https://example.com").assignment(provider: "auto", model: "", effortSelection: "keep", catalog: [], profile: "work") == nil)
    }

    @Test("Catalog pins and reasoning inheritance require explicit valid selections")
    func pins() throws {
        let catalog = [CocoAuxiliaryProvider(id: "test", name: "Test", models: ["m"])]
        #expect(task().assignment(provider: "test", model: "missing", effortSelection: "keep", catalog: catalog, profile: "work") == nil)
        #expect(task().assignment(provider: "auto", model: "m", effortSelection: "keep", catalog: catalog, profile: "work") == nil)
        let body = try #require(task().assignment(provider: "test", model: "m", effortSelection: "inherit", catalog: catalog, profile: "work", confirmed: true))
        #expect(body["reasoning_effort"] is NSNull)
        #expect(body["confirm_expensive_model"] as? Bool == true)
        #expect(!task().matches(body, prior: task()))
    }

    @Test("Host inventory excludes ambiguous tasks and unsupported provider choices")
    func inventory() throws {
        let row: [String: Any] = ["task": "plugin_task", "provider": "auto", "model": "", "base_url": "",
                                 "inherit_from": "vision", "effective": ["provider": "test", "model": "m"]]
        let tasks = try #require(CocoAuxiliaryTask.inventory(["tasks": [row]]))
        #expect(tasks.first?.effectiveModel == "m")
        #expect(tasks.first?.inheritedFrom == "vision")
        #expect(CocoAuxiliaryTask.inventory(["tasks": [row, row]]) == nil)
        let provider: [String: Any] = ["slug": "test", "models": ["m", "m"], "is_user_defined": false]
        var custom = provider; custom["slug"] = "custom"; custom["is_user_defined"] = true
        var unauthenticated = provider; unauthenticated["slug"] = "other"; unauthenticated["authenticated"] = false
        let catalog = try #require(CocoAuxiliaryProvider.inventory(["providers": [provider, custom, unauthenticated]]))
        #expect(catalog.map(\.id) == ["test"])
        #expect(catalog.first?.models == ["m"])
    }
}


@Suite("Advanced model preferences")
struct CocoAdvancedModelPreferenceTests {
    private func snapshot(pin: Int = 8192) throws -> CocoAdvancedModelSnapshot {
        try #require(CocoAdvancedModelSnapshot.parse(
            info: ["model": "m", "provider": "p", "config_context_length": pin,
                   "auto_context_length": 32768, "effective_context_length": pin == 0 ? 32768 : pin],
            rawConfig: ["model": "m", "model_context_length": pin, "agent": ["reasoning_effort": "high", "text_verbosity": "low"]]))
    }

    @Test("Context override resets explicitly without replacing the model route")
    func contextReset() throws {
        let original = try snapshot()
        let body = try #require(original.patch(context: 0, effort: "high", verbosity: "low"))
        #expect((body["model"] as? [String: Int]) == ["context_length": 0])
        #expect(body["agent"] == nil)
        #expect(original.patch(context: 8192, effort: "high", verbosity: "low") == nil)
        #expect(CocoAdvancedModelSnapshot.contextValue("") == 0)
        #expect(CocoAdvancedModelSnapshot.contextValue("12") == nil)
        #expect(CocoAdvancedModelSnapshot.contextValue("-1") == nil)
    }

    @Test("Reasoning reset and verbosity changes are narrow partial patches")
    func generation() throws {
        let original = try snapshot()
        let body = try #require(original.patch(context: 8192, effort: "automatic", verbosity: "medium"))
        let agent = try #require(body["agent"] as? [String: Any])
        #expect(agent["reasoning_effort"] is NSNull)
        #expect(agent["text_verbosity"] as? String == "medium")
        #expect(agent["reasoning_overrides"] == nil)
        #expect(body["model"] == nil)
    }

    @Test("An incompatible model snapshot cannot be edited")
    func mismatchedModel() {
        #expect(CocoAdvancedModelSnapshot.parse(
            info: ["model": "a", "provider": "p", "config_context_length": 0, "auto_context_length": 0, "effective_context_length": 0],
            rawConfig: ["model": "b", "model_context_length": 0]) == nil)
    }
}

@Suite("Mixture of Agents preferences")
struct CocoMoaSettingsTests {
    private func preset(provider: String = "p", model: String = "m") -> CocoMoaPreset {
        CocoMoaPreset(enabled: true,
            referenceModels: [CocoMoaSlot(provider: provider, model: model, reasoningEffort: nil, enabled: true)],
            aggregator: CocoMoaSlot(provider: provider, model: model, reasoningEffort: nil, enabled: nil),
            referenceTemperature: nil, aggregatorTemperature: nil, referenceTimeout: 60,
            degradedReferencePolicy: "loud", fanout: "user_turn")
    }

    @Test("Preset edit preserves all other presets and active/default selections")
    func preserve() throws {
        let original = CocoMoaSnapshot(defaultPreset: "one", activePreset: "two",
                                       presets: ["one": preset(), "two": preset(model: "other")], privacyFilter: "off")
        var changed = preset()
        changed.referenceTemperature = 0.6
        let updated = try #require(original.replacing("one", with: changed, catalog: []))
        #expect(updated.presets["two"] == original.presets["two"])
        #expect(updated.activePreset == "two")
        #expect(updated.defaultPreset == "one")
        let body = try updated.payload(profile: "work")
        #expect(body["privacy_filter"] == nil)
        #expect(body["profile"] as? String == "work")
        #expect(CocoMoaSnapshot.parse(try JSONEncoder().encode(updated)) == updated)
    }

    @Test("Invalid and recursive reference routes are rejected")
    func invalid() {
        let original = CocoMoaSnapshot(defaultPreset: "one", activePreset: "", presets: ["one": preset()], privacyFilter: nil)
        #expect(original.replacing("one", with: preset(provider: "moa"), catalog: []) == nil)
        #expect(original.replacing("one", with: preset(model: "unlisted"), catalog: []) == nil)
        var empty = preset(); empty.referenceModels = []
        #expect(original.replacing("one", with: empty, catalog: []) == nil)
        #expect(CocoMoaPreset.temperature("nan") == nil)
        #expect(CocoMoaPreset.temperature("2.1") == nil)
        #expect(CocoMoaPreset.temperature("0,5") == 0.5)
    }
}


@Suite("External CLI provider accounts")
struct CocoCLIProviderTests {
    private func provider() throws -> CocoOAuthAccount {
        try #require(CocoOAuthAccount.inventory(from: ["providers": [
            ["id": "test", "name": "Test", "flow": "external", "cli_login": ["accounts": true],
             "status": ["logged_in": true, "auth_verified": false]] as [String: Any]
        ]])?.first)
    }

    @Test("CLI availability does not imply a verified login")
    func capabilities() throws {
        var row = try provider()
        #expect(row.cliLogin && row.cliAccounts)
        #expect(row.state == "Not signed in")
        #expect(CocoCLIAccount.allowsStart(target: "new", provider: row, rows: []))
        row.cliMissing = true
        #expect(!CocoCLIAccount.allowsStart(target: "primary", provider: row, rows: []))
    }

    @Test("Pooled account identity is scoped and reserved targets cannot be returned as rows")
    func inventory() throws {
        let row: [String: Any] = ["id": "a1", "label": "Account", "state": "ready", "can_sign_in": true]
        let payload: [String: Any] = ["provider": "test", "accounts": [row]]
        let rows = try #require(CocoCLIAccount.inventory(payload, provider: "test"))
        let provider = try provider()
        #expect(CocoCLIAccount.allowsStart(target: "a1", provider: provider, rows: rows))
        #expect(!CocoCLIAccount.allowsStart(target: "missing", provider: provider, rows: rows))
        #expect(CocoCLIAccount.inventory(payload, provider: "other") == nil)
        var reserved = row; reserved["id"] = "new"
        #expect(CocoCLIAccount.inventory(["provider": "test", "accounts": [reserved]], provider: "test") == nil)
        #expect(CocoCLIAccount.inventory(["provider": "test", "accounts": [row, row]], provider: "test") == nil)
    }

    @Test("CLI sessions require the selected account and a remote HTTPS authorization link")
    func session() throws {
        let object: [String: Any] = ["session_id": "sid-1", "flow": "cli_login", "account": "new",
                                     "expires_in": 900, "poll_interval": 1]
        let session = try #require(CocoCLILoginSession.parse(object, target: "new"))
        #expect(session.interval == 2)
        #expect(CocoCLILoginSession.parse(object, target: "primary") == nil)
        #expect(!session.matchesPoll(["session_id": "sid-1", "account": "primary"]))
        #expect(session.matchesPoll(["session_id": "sid-1", "account": "new"]))
        #expect(CocoCLILoginSession.authorizationURL(["auth_url": "https://example.com/login"]) != nil)
        #expect(CocoCLILoginSession.authorizationURL(["auth_url": "http://example.com/login"]) == nil)
        #expect(CocoCLILoginSession.authorizationURL(["callback_url": "https://example.com/login"]) == nil)
        #expect(CocoCLILoginSession.authorizationURL(["auth_url": "https://localhost/login"]) == nil)
    }
}


@Suite("Guarded profile lifecycle")
@MainActor
struct CocoProfileLifecycleTests {
    private func inventory(running: Bool = false, active: String = "default", pending: [String] = []) throws -> CocoProfileLifecycleInventory {
        try #require(CocoProfileLifecycleInventory.parse(profiles: [
            "profiles": [
                ["name": "default", "is_default": true, "gateway_running": true],
                ["name": "work", "is_default": false, "gateway_running": running]
            ],
            "unfinished_deletes": pending.map { ["name": $0] }
        ], active: ["active": active, "current": "default"]))
    }

    @Test("Default, selected, running, active and unfinished profiles are protected")
    func protectedProfiles() throws {
        let normal = try inventory()
        #expect(normal.blocker(name: "work", selected: "default") == nil)
        #expect(normal.blocker(name: "default", selected: "work") != nil)
        #expect(normal.blocker(name: "work", selected: "work") != nil)
        let running = try inventory(running: true)
        let active = try inventory(active: "work")
        let unfinished = try inventory(pending: ["work"])
        #expect(running.blocker(name: "work", selected: "default") != nil)
        #expect(active.blocker(name: "work", selected: "default") != nil)
        #expect(unfinished.blocker(name: "work", selected: "default") != nil)
        #expect(normal.blocker(name: "work", selected: "default", replacement: "default") != nil)
        #expect(normal.blocker(name: "work", selected: "default", replacement: "work") != nil)
        #expect(normal.blocker(name: "work", selected: "default", replacement: "new-work") == nil)
    }

    @Test("Missing lifecycle metadata cannot authorize a mutation")
    func incomplete() {
        #expect(CocoProfileLifecycleInventory.parse(profiles: ["profiles": ["default", "work"]],
                                                    active: ["active": "default", "current": "default"]) == nil)
        #expect(CocoProfileLifecycleInventory.parse(profiles: ["profiles": [
            ["name": "default", "is_default": true, "gateway_running": false]
        ], "unfinished_deletes": [] as [[String: String]]], active: ["active": "default"]) == nil)
    }

    @Test("Conversation and last-open records prevent name reuse without modifying files")
    func cachedConversation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ConversationCache(directory: directory)
        #expect(try !cache.hasProfileData(server: "https://host", profile: "work"))
        let id = ConversationCache.id(server: "https://host", profile: "work", session: "chat")
        let record = CachedConversation(messages: [], reading: nil, draft: "Keep this draft", savedAt: Date())
        #expect(cache.save(record, id: id))
        #expect(try cache.hasProfileData(server: "https://host", profile: "work"))
        #expect(try !cache.hasProfileData(server: "https://host", profile: "other"))
        #expect(cache.load(id)?.draft == "Keep this draft")
        cache.lastID = ConversationCache.id(server: "https://host", profile: "other", session: "chat")
        #expect(try cache.hasProfileData(server: "https://host", profile: "other"))
    }

    @Test("Unconfirmed outbox records and process-local attachment drafts block lifecycle changes")
    func recoveryAndAttachments() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ConversationCache(directory: directory)
        let server = StoredHermesServer(address: "https://host", username: "test", password: "",
                                        installID: "test-install", version: nil, profile: "work")
        let target = OutgoingTarget(server: server, session: "chat")
        var message = ChatMessage(isUser: true, text: "Keep unsent data")
        message.delivery = .unconfirmed
        let record = OutgoingRecord(target: target, message: message, text: message.text,
                                    attachments: [], queuedOffline: true)
        try cache.saveOutgoing(record, new: true)
        #expect(try cache.hasProfileData(server: server.address, profile: "work"))
        #expect(try !cache.hasProfileData(server: server.address, profile: "other"))
        #expect(try cache.readOutgoing(message.id).target == target)
        var drafts = ComposerAttachmentDrafts()
        let scope = try #require(ComposerDraftScope(server: server, conversation: target.conversation))
        let profileDraftAccepted = drafts.replace([ComposerAttachment.paste("keep this")], in: scope)
        #expect(profileDraftAccepted)
        #expect(drafts.hasDraft(profile: "work"))
        #expect(!drafts.hasDraft(profile: "other"))
    }

    @Test("Unreadable local cache fails closed")
    func corruptCache() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: directory.appendingPathComponent("corrupt.json"))
        #expect(throws: (any Error).self) {
            try cacheForLifecycle(directory).hasProfileData(server: "https://host", profile: "work")
        }
    }

    private func cacheForLifecycle(_ directory: URL) -> ConversationCache {
        ConversationCache(directory: directory)
    }
}


@Suite("Settings capability authority")
struct CocoCapabilityAuthorityTests {
    @Test("Skill and toolset writes retain the displayed profile")
    func profilePayload() throws {
        let skill = try #require(CocoCapabilityMutation.payload(name: "category/example", enabled: false, profile: "work", skill: true))
        #expect(skill["profile"] as? String == "work")
        #expect(skill["name"] as? String == "category/example")
        let tool = try #require(CocoCapabilityMutation.payload(name: "web", enabled: true, profile: "work", skill: false))
        #expect(tool["profile"] as? String == "work")
        #expect(tool["name"] == nil)
        #expect(CocoCapabilityMutation.payload(name: "../web", enabled: true, profile: "work", skill: false) == nil)
        #expect(CocoCapabilityMutation.payload(name: "web", enabled: true, profile: "", skill: false) == nil)
    }

    @Test("Capability receipts must confirm the same row and choice")
    func receipts() {
        #expect(CocoCapabilityMutation.receipt(["ok": true, "name": "web", "enabled": true], name: "web", enabled: true))
        #expect(!CocoCapabilityMutation.receipt(["ok": true, "name": "other", "enabled": true], name: "web", enabled: true))
        #expect(!CocoCapabilityMutation.receipt(["ok": true, "name": "web", "enabled": false], name: "web", enabled: true))
        #expect(!CocoCapabilityMutation.receipt(["ok": true], name: "web", enabled: true))
    }

    @Test("Model routing uses canonical provider identifiers, never display labels")
    func providerIdentifiers() {
        #expect(CocoSettingsModelCatalog.providerID(["slug": "openai-codex", "name": "OpenAI Codex"]) == "openai-codex")
        #expect(CocoSettingsModelCatalog.providerID(["name": "OpenAI Codex"]) == nil)
        #expect(CocoSettingsModelCatalog.providerID(["id": "test", "name": "Display"]) == "test")
    }
}
