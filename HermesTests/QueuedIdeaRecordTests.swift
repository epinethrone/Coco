import Testing
import Foundation
@testable import Hermes

@Suite("Queued records: curated ideas, ambiguity and FIFO")
struct QueuedIdeaRecordTests {
    private func server() -> StoredHermesServer {
        StoredHermesServer(address: "https://hermes.example", username: "alice", password: "",
                           installID: "installation-a", version: "1.0.4", profile: "default")
    }
    private func disk() -> ConversationCache {
        ConversationCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-idea-queue-\(UUID().uuidString)", isDirectory: true))
    }
    private func record(_ text: String, delivery: OutgoingDelivery = .waiting, idea: Idea? = nil,
                        quote: IdeaQuote? = nil, id: String? = nil, session: String = "a") -> OutgoingRecord {
        var message = ChatMessage(isUser: true, text: text)
        message.delivery = delivery
        if let idea { message.idea = IdeaQuote(emoji: idea.emoji, title: idea.title, excerpt: idea.excerpt) }
        if let quote { message.idea = quote }
        return OutgoingRecord(target: OutgoingTarget(server: server(), session: session), message: message,
                              text: text, attachments: [], queuedOffline: true, curatedIdeaID: id)
    }

    @Test("Ordinary, uncertain and accepted records are not held for idea review")
    func ordinaryRecords() {
        for state: OutgoingDelivery in [.waiting, .unconfirmed, .accepted] {
            #expect(!record("hello", delivery: state).requiresIdeaReview)
        }
    }

    @Test("A curated record matching the catalog exactly may send; any drift is held")
    func curatedPositiveAndMismatch() throws {
        let idea = try #require(Idea.catalog.first)
        let good = record(idea.prompt, idea: idea, id: idea.id)
        #expect(!good.requiresIdeaReview)
        #expect(good.canSend(to: good.target, explicit: false))
        let edited = record(idea.prompt + " ", idea: idea, id: idea.id)
        #expect(edited.requiresIdeaReview)
        #expect(!edited.canSend(to: edited.target, explicit: true))
        let wrongTitle = record(idea.prompt, quote: IdeaQuote(emoji: idea.emoji, title: idea.title + "!", excerpt: idea.excerpt), id: idea.id)
        #expect(wrongTitle.requiresIdeaReview)
        let unknown = record(idea.prompt, idea: idea, id: "not-in-catalog")
        #expect(unknown.requiresIdeaReview)
    }

    @Test("Legacy idea records without a curated marker, and marker without a quote, are held")
    func legacyIdeaRecords() throws {
        let idea = try #require(Idea.catalog.first)
        #expect(record(idea.prompt, idea: idea, id: nil).requiresIdeaReview)
        #expect(record(idea.prompt, id: idea.id).requiresIdeaReview)
        let old = record(idea.prompt, idea: idea, id: nil)
        #expect(!old.canSend(to: old.target, explicit: true))
    }

    @Test("Comparison is byte exact, so NFC and NFD forms differ")
    func exactUTF8() {
        let nfc = "\u{00E9}", nfd = "e\u{0301}"
        #expect(nfc == nfd)
        #expect(!OutgoingRecord.sameUTF8(nfc, nfd))
        #expect(OutgoingRecord.sameUTF8(nfc, "\u{00E9}"))
    }

    @Test("A held legacy idea survives a reload in order and is never made sendable")
    func reloadKeepsOrderAndHold() throws {
        let cache = disk()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let idea = try #require(Idea.catalog.first)
        let first = record("one")
        let held = record(idea.prompt, idea: idea, id: nil)
        let last = record("three")
        for r in [first, held, last] { try cache.saveOutgoing(r, new: true) }
        let restored = try cache.outgoingRecords()
        #expect(restored.map(\.text) == ["one", idea.prompt, "three"])
        #expect(restored[1].requiresIdeaReview)
        #expect(restored[1].message.delivery == .waiting)
        #expect(!restored[1].canSend(to: restored[1].target, explicit: true))
        #expect(!restored[0].requiresIdeaReview && !restored[2].requiresIdeaReview)
    }
}
