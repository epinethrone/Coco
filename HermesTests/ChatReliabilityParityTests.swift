import Testing
import Foundation
@testable import Hermes

@Suite("Chat reliability parity: receipt states and replay windows")
struct ChatReliabilityReceiptTests {
    @Test("Only a never-sent record may leave without a new explicit action")
    func automaticSendOnlyForLocalAdmission() {
        for state in SubmissionReceiptState.allCases {
            #expect(state.allowsAutomaticSend == (state == .localAdmitted))
        }
    }

    @Test("Receipt states follow delivery evidence and bound work only")
    func projection() {
        typealias S = SubmissionReceiptState
        #expect(S.project(delivery: .waiting, phase: nil) == .localAdmitted)
        #expect(S.project(delivery: .sending, phase: nil) == .ambiguous)
        #expect(S.project(delivery: .unconfirmed, phase: nil) == .ambiguous)
        // Open or finished Activity without a receipt never upgrades delivery.
        #expect(S.project(delivery: .unconfirmed, phase: .complete) == .ambiguous)
        #expect(S.project(delivery: .unconfirmed, phase: nil, hostReceipt: true) == .hostAccepted)
        #expect(S.project(delivery: .accepted, phase: nil) == .hostAccepted)
        #expect(S.project(delivery: .accepted, phase: .submitted) == .executing)
        #expect(S.project(delivery: .accepted, phase: .running) == .executing)
        #expect(S.project(delivery: .accepted, phase: .paused) == .executing)
        #expect(S.project(delivery: .accepted, phase: .complete) == .verifiedComplete)
        // Delivery proven, success not: failed or interrupted is not complete.
        #expect(S.project(delivery: .accepted, phase: .failed) == .hostAccepted)
        #expect(S.project(delivery: .accepted, phase: .interrupted) == .hostAccepted)
        #expect(S.project(delivery: .accepted, phase: .unknown) == .hostAccepted)
        #expect(S.project(delivery: nil, phase: .running) == nil)
        #expect(S.project(delivery: nil, phase: .running, hostReceipt: true) == .executing)
        // A receipt for a record that never crossed the network is contradictory.
        #expect(S.project(delivery: .waiting, phase: nil, hostReceipt: true) == .ambiguous)
    }

    private func reply(epoch: String = "e1", truncated: Bool = false, snapshot: Bool? = nil,
                       latest: Int = 10, events: [[String: Any]]? = []) -> [String: Any] {
        var out: [String: Any] = ["replay_epoch": epoch, "epoch": epoch, "truncated": truncated,
                                  "snapshot_required": snapshot ?? truncated, "latest_seq": latest,
                                  "last_sequence": latest, "count": events?.count ?? 0]
        if let events { out["events"] = events }
        return out
    }

    @Test("A contiguous replay is used; every host refetch verdict is not")
    func replayClassification() {
        let events: [[String: Any]] = [["type": "message.complete", "seq": 4], ["type": "message.delta", "seq": 5]]
        #expect(ReplayWindow.classify(reply(events: events), expectedEpoch: "e1", cursor: 3) == .contiguous(count: 2))
        #expect(ReplayWindow.classify(reply(events: []), expectedEpoch: "e1", cursor: 10) == .contiguous(count: 0))
        #expect(ReplayWindow.classify(nil, expectedEpoch: "e1", cursor: 0) == .refetch(.noAnswer))
        #expect(ReplayWindow.classify(reply(epoch: "e2"), expectedEpoch: "e1", cursor: 0) == .refetch(.epochChanged))
        #expect(ReplayWindow.classify(reply(truncated: true, events: []), expectedEpoch: "e1", cursor: 0) == .refetch(.truncated))
        #expect(ReplayWindow.classify(reply(truncated: true, latest: 10), expectedEpoch: "e1", cursor: 40) == .refetch(.cursorAhead))
        // Either flag alone is enough to refuse the window.
        #expect(!ReplayWindow.classify(reply(truncated: false, snapshot: true), expectedEpoch: "e1", cursor: 0).isContiguous)
        #expect(!ReplayWindow.classify(reply(truncated: true, snapshot: false), expectedEpoch: "e1", cursor: 0).isContiguous)
        #expect(ReplayWindow.classify(reply(events: nil), expectedEpoch: "e1", cursor: 0) == .refetch(.malformed))
        // The legacy process epoch is not a canonical replay epoch.
        #expect(ReplayWindow.classify(["epoch": "e1", "truncated": false, "snapshot_required": false, "events": []],
                                      expectedEpoch: "e1", cursor: 0) == .refetch(.malformed))
        // Missing flags are not a clean window.
        #expect(ReplayWindow.classify(["replay_epoch": "e1", "events": []], expectedEpoch: "e1", cursor: 0) == .refetch(.truncated))
    }

    @Test("Stored rows prove a submission only by exact id on a durable user row")
    func historyReceipts() throws {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let json = String(data: try JSONSerialization.data(withJSONObject: ["submission_id": b.uuidString]), encoding: .utf8)!
        let rows: [[String: Any]] = [
            ["role": "user", "row_id": 4, "text": "first", "display_metadata": ["submission_id": a.uuidString]],
            // Older hosts send the metadata as JSON text.
            ["role": "user", "row_id": 5, "text": "second", "display_metadata": json],
            // A REST wire row names its stored id as `id`.
            ["role": "user", "id": 6, "content": "third", "display_metadata": ["submission_id": c.uuidString]],
            // Not a stored row: no durable identity.
            ["role": "user", "text": "fourth", "display_metadata": ["submission_id": d.uuidString]],
            // Assistant rows never prove a user's submission.
            ["role": "assistant", "row_id": 7, "display_metadata": ["submission_id": d.uuidString]],
            ["role": "user", "id": true, "display_metadata": ["submission_id": d.uuidString]],
            ["role": "user", "row_id": 8, "display_metadata": ["submission_id": "onboarding-opening:run"]],
            ["role": "user", "row_id": 9, "text": "Same words, no id"],
        ]
        #expect(HistorySubmissionReceipts.acceptedSubmissionIDs(in: rows) == [a, b, c])
    }
}

@Suite("Chat reliability parity: conversation-scoped recovery")
@MainActor
struct ChatReliabilityRecoveryTests {
    private func cache() -> ConversationCache {
        ConversationCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-reliability-tests-\(UUID().uuidString)", isDirectory: true))
    }

    private func server() -> StoredHermesServer {
        StoredHermesServer(address: "https://hermes.example", username: "test", password: "",
                           installID: "verified-install", version: "0.21.4", profile: "default")
    }

    private func fixture(_ cache: ConversationCache, session: String = "durable-session") -> ChatHarness {
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server(), connected: true)
        let h = ChatHarness(cache: cache, connection: connection)
        h.chat.storedKey = session
        h.chat.shownID = ConversationCache.id(server: server().address, profile: "default", session: session)
        h.gateway.canonical = true
        h.gateway.reply = ["status": "queued"]
        h.chat.attachForSubmissionTest()
        return h
    }

    private func settle(_ h: ChatHarness) async {
        for _ in 0..<4 { await h.settle() }
    }

    private func image() -> ComposerAttachment {
        ComposerAttachment(kind: .image, name: "plan.png", data: Data([1, 2, 3]), thumbnail: nil)
    }

    @Test("A stored row with the exact submission id settles a lost receipt without a resend")
    func historyRecoversLostReceipt() async throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let h = fixture(disk)
        h.gateway.failure = HermesRPCError(code: -2, message: "lost reply")
        let message = ChatMessage(isUser: true, text: "Book the table")
        #expect(h.chat.enqueueOutgoing(message, text: message.text, attachments: []))
        await settle(h)
        #expect(try disk.outgoingRecords().first?.message.delivery == .unconfirmed)
        // prompt.submit was attempted: this is not a pre-submit failure.
        #expect(h.chat.attachmentFailure(for: message.id) == nil)
        #expect(h.chat.submissionReceiptState(message.id) == .ambiguous)
        h.gateway.failure = nil
        let conversation = try #require(h.chat.shownID)

        // Matching words, another conversation, or a non-durable row prove nothing.
        h.chat.reconcileOutgoingFromHistory([["role": "user", "row_id": 3, "text": message.text]], conversation: conversation)
        h.chat.reconcileOutgoingFromHistory([["role": "user", "row_id": 3,
                                              "display_metadata": ["submission_id": message.id.uuidString]]],
                                            conversation: conversation + "-other")
        h.chat.reconcileOutgoingFromHistory([["role": "user",
                                              "display_metadata": ["submission_id": message.id.uuidString]]],
                                            conversation: conversation)
        #expect(try disk.outgoingRecords().first?.message.delivery == .unconfirmed)

        h.chat.reconcileOutgoingFromHistory([["role": "user", "row_id": 3, "text": message.text,
                                              "display_metadata": ["submission_id": message.id.uuidString]]],
                                            conversation: conversation)
        await settle(h)
        let pending = try disk.outgoingRecords().filter { $0.message.delivery?.isPending == true }
        #expect(pending.isEmpty)
        #expect(h.messages.first(where: { $0.id == message.id })?.delivery == .accepted)
        #expect(h.gateway.calls.filter { $0.method == "prompt.submit" }.count == 1)
    }

    @Test("A refused upload leaves the record unconfirmed, sends no prompt, and allows one explicit retry")
    func refusedUploadRetry() async throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let h = fixture(disk)
        h.gateway.reply = ["attached": false]
        let message = ChatMessage(isUser: true, text: "See the plan")
        #expect(h.chat.enqueueOutgoing(message, text: message.text, attachments: [image()]))
        await settle(h)
        #expect(h.gateway.calls.map(\.method) == ["image.attach_bytes"])
        #expect(try disk.outgoingRecords().first?.message.delivery == .unconfirmed)
        let failure = try #require(h.chat.attachmentFailure(for: message.id))
        #expect(failure.cause == .attachmentRefused)
        #expect(failure.stagingClean)
        #expect(h.chat.sessionNotice == "An attachment could not be uploaded. The message was not sent.")

        // Nothing is resent automatically on a later drain or foreground.
        h.chat.attachForSubmissionTest()
        await settle(h)
        #expect(h.gateway.calls.map(\.method) == ["image.attach_bytes"])

        h.gateway.reply = ["status": "queued", "attached": true, "path": "/srv/uploads/plan.png"]
        #expect(h.chat.retryAfterAttachmentFailure(message.id))
        await settle(h)
        let methods = h.gateway.calls.map(\.method)
        #expect(methods.filter { $0 == "prompt.submit" }.count == 1)
        #expect(h.gateway.calls.last(where: { $0.method == "prompt.submit" })?.params["submission_id"] as? String
                == message.id.uuidString)
        #expect(h.messages.first(where: { $0.id == message.id })?.delivery == .accepted)
        // The evidence is consumed: a second retry is refused.
        #expect(!h.chat.retryAfterAttachmentFailure(message.id))
        #expect(h.gateway.calls.filter { $0.method == "prompt.submit" }.count == 1)
    }

    @Test("An unanswered picture upload may still be staged, so no retry is offered")
    func unansweredUploadIsNotRetried() async throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let h = fixture(disk)
        h.gateway.failure = HermesRPCError(code: -2, message: "timed out")
        let message = ChatMessage(isUser: true, text: "See the plan")
        #expect(h.chat.enqueueOutgoing(message, text: message.text, attachments: [image()]))
        await settle(h)
        #expect(!h.gateway.calls.contains { $0.method == "prompt.submit" })
        let failure = try #require(h.chat.attachmentFailure(for: message.id))
        #expect(failure.cause == .attachmentUnanswered)
        #expect(!failure.stagingClean)
        h.gateway.failure = nil
        let before = h.gateway.calls.count
        #expect(!h.chat.retryAfterAttachmentFailure(message.id))
        await settle(h)
        #expect(h.gateway.calls.count == before)
        #expect(try disk.outgoingRecords().first?.message.delivery == .unconfirmed)
    }

    @Test("Upload evidence is scoped to its conversation and lost on relaunch")
    func scopedEvidence() async throws {
        let disk = cache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }
        let h = fixture(disk)
        h.gateway.reply = ["attached": false]
        let message = ChatMessage(isUser: true, text: "See the plan")
        #expect(h.chat.enqueueOutgoing(message, text: message.text, attachments: [image()]))
        await settle(h)
        #expect(h.chat.attachmentFailure(for: message.id) != nil)

        // Another conversation in the same app session cannot see or retry it.
        let other = fixture(disk, session: "another-session")
        #expect(other.chat.attachmentFailure(for: message.id) == nil)
        #expect(!other.chat.retryAfterAttachmentFailure(message.id))

        // A relaunched chat has no in-memory evidence and fails closed.
        let relaunched = fixture(disk)
        relaunched.gateway.reply = ["status": "queued", "attached": true, "path": "/srv/uploads/plan.png"]
        await settle(relaunched)
        #expect(relaunched.chat.attachmentFailure(for: message.id) == nil)
        #expect(!relaunched.chat.retryAfterAttachmentFailure(message.id))
        #expect(!relaunched.gateway.calls.contains { $0.method == "prompt.submit" })
        #expect(try disk.outgoingRecords().first?.message.delivery == .unconfirmed)
    }

    @Test("Coordinator lookups are exact and bounded")
    func coordinatorBounds() {
        let coordinator = ChatReliabilityCoordinator()
        let id = UUID()
        coordinator.notePreSubmitFailure(.init(id: id, conversation: "a", cause: .attachmentRefused, stagingClean: true))
        #expect(coordinator.failure(for: id, conversation: "a") != nil)
        #expect(coordinator.failure(for: id, conversation: "b") == nil)
        coordinator.notePreSubmitFailure(.init(id: id, conversation: "a", cause: .routeChanged, stagingClean: true))
        #expect(coordinator.failures.count == 1)
        #expect(coordinator.failure(for: id, conversation: "a")?.cause == .routeChanged)
        for _ in 0..<(ChatReliabilityCoordinator.capacity + 10) {
            coordinator.notePreSubmitFailure(.init(id: UUID(), conversation: "a", cause: .attachmentRefused, stagingClean: true))
        }
        #expect(coordinator.failures.count == ChatReliabilityCoordinator.capacity)
        coordinator.clear(id)
        #expect(coordinator.failure(for: id, conversation: "a") == nil)
        #expect(ChatReliabilityCoordinator.cause(of: CancellationError()) == .routeChanged)
        #expect(ChatReliabilityCoordinator.cause(of: HermesRPCError(code: -1, message: "")) == .attachmentRefused)
        #expect(ChatReliabilityCoordinator.cause(of: HermesRPCError(code: -32000, message: "")) == .attachmentUnanswered)
    }
}

@Suite("Chat reliability parity: in-conversation search")
struct ChatInConversationSearchTests {
    private func message(_ text: String, user: Bool = false, server: String? = nil) -> ChatMessage {
        var m = ChatMessage(isUser: user, text: text)
        m.serverID = server
        return m
    }

    @Test("Matches ignore case, accents and width, and count each occurrence")
    func matching() {
        let a = message("Café plans for Friday", user: true)
        let b = message("The CAFE opens at nine. cafe two.")
        let c = message("Nothing here")
        let search = ChatInConversationSearch(query: "  cafe ", messages: [a, b, c], reachedStart: true)
        #expect(search.hits.map(\.messageID) == [a.id, b.id, b.id])
        #expect(search.hits.map(\.occurrence) == [0, 0, 1])
        #expect(ChatInConversationSearch(query: "ｃａｆｅ", messages: [a], reachedStart: true).hits.count == 1)
        #expect(ChatInConversationSearch(query: "   ", messages: [a, b], reachedStart: true).hits.isEmpty)
    }

    @Test("Attachment names are searchable; design samples are not")
    func searchableText() {
        var file = message("See attached", user: true)
        file.attachments = [MessageAttachment(kind: .file, name: "budget-2027.xlsx", path: "/tmp/budget-2027.xlsx",
                                              content: nil, tokens: nil, isPaste: false)]
        var sample = message("budget sample")
        sample.isSample = true
        let search = ChatInConversationSearch(query: "budget", messages: [file, sample], reachedStart: true)
        #expect(search.hits.map(\.messageID) == [file.id])
    }

    @Test("Navigation starts at the newest match and wraps both ways")
    func navigation() {
        let rows = (0..<3).map { message("match \($0)") }
        var search = ChatInConversationSearch(query: "match", messages: rows, reachedStart: true)
        #expect(search.current?.messageID == rows[2].id)
        search.next()
        #expect(search.current?.messageID == rows[0].id)
        search.previous()
        #expect(search.current?.messageID == rows[2].id)
        search.previous()
        #expect(search.current?.messageID == rows[1].id)
        var empty = ChatInConversationSearch(query: "zzz", messages: rows, reachedStart: true)
        empty.next()
        #expect(empty.current == nil)
    }

    @Test("No matches is only definite when the transcript start was reached")
    func partialIsNotEmpty() {
        let rows = [message("hello")]
        #expect(ChatInConversationSearch(query: "zzz", messages: rows, reachedStart: true).isDefinitelyEmpty)
        #expect(!ChatInConversationSearch(query: "zzz", messages: rows, reachedStart: false).isDefinitelyEmpty)
    }

    @Test("Older fetched rows precede the screen and shown rows are searched once")
    func combine() {
        let shown = message("budget now", server: "row-10")
        let local = message("budget pending")
        let olderDup = message("budget now", server: "row-10")
        let older = message("budget then", server: "row-2")
        let olderAgain = message("budget then", server: "row-2")
        let combined = ChatInConversationSearch.combine(loaded: [shown, local], older: [older, olderAgain, olderDup])
        #expect(combined.map(\.id) == [older.id, shown.id, local.id])
        #expect(ChatInConversationSearch(query: "budget", messages: combined, reachedStart: true).hits.count == 3)
    }

    @Test("History pages use the latest cursor contract and prove the start only explicitly")
    func historyPages() throws {
        let first = ConversationHistoryPage.query(profile: "work", cursor: nil)
        #expect(first.map(\.name) == ["profile", "order", "limit", "include_compacted"])
        #expect(first.first { $0.name == "order" }?.value == "latest")
        #expect(first.first { $0.name == "include_compacted" }?.value == "true")
        let next = ConversationHistoryPage.query(profile: "work", cursor: "abc")
        #expect(next.first { $0.name == "before_cursor" }?.value == "abc")
        #expect(next.first { $0.name == "offset" } == nil)

        func data(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object) }
        let more = try #require(ConversationHistoryPage.parse(data([
            "messages": [["role": "user", "content": "x"]],
            "pagination": ["has_more": true, "next_cursor": "c2"]])))
        #expect(more.rows.count == 1)
        #expect(more.hasMore && more.canContinue && more.nextCursor == "c2")
        let end = try #require(ConversationHistoryPage.parse(data(["messages": [], "pagination": ["has_more": false, "next_cursor": NSNull()]])))
        #expect(!end.hasMore && !end.canContinue)
        // A page that does not say is not proof of the start.
        let unknown = try #require(ConversationHistoryPage.parse(data(["messages": []])))
        #expect(unknown.hasMore && !unknown.canContinue)
        let stuck = try #require(ConversationHistoryPage.parse(data(["messages": [], "pagination": ["has_more": true]])))
        #expect(stuck.hasMore && !stuck.canContinue)
        #expect(try ConversationHistoryPage.parse(data(["sessions": []])) == nil)
    }
}
