import XCTest
@testable import Hermes

final class FeedContextTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testAutomaticSelectionIsRecentBoundedAndDeterministic() {
        let sessions = (0..<10).map {
            FeedContextSession(id: "chat-\($0)", title: "Test", lastActive: now.addingTimeInterval(Double($0)))
        }
        let selected = FeedContextPolicy.automaticSelection(sessions)
        XCTAssertEqual(selected, Set((4..<10).map { "chat-\($0)" }))
        XCTAssertEqual(selected, FeedContextPolicy.automaticSelection(Array(sessions.reversed())))
        XCTAssertTrue(FeedContextPolicy.automaticSelection([]).isEmpty)
    }

    func testCatalogRejectsUnprovenProfileAndCorruptStorage() throws {
        let wrong = Data(#"{"sessions":[{"id":"chat-a","profile":"other","source":"gui","archived":false,"last_active":1800000000}]}"#.utf8)
        XCTAssertThrowsError(try FeedContextPolicy.catalog(wrong, profile: "default", now: now))
        let missing = Data(#"{"sessions":[{"id":"chat-a","source":"gui","archived":false,"last_active":1800000000}]}"#.utf8)
        XCTAssertThrowsError(try FeedContextPolicy.catalog(missing, profile: "default", now: now))
        let corrupt = Data(#"{"sessions":[],"storage":{"default":"corrupt"}}"#.utf8)
        XCTAssertThrowsError(try FeedContextPolicy.catalog(corrupt, profile: "default", now: now))
    }

    func testCatalogOnlyIncludesRecentInteractiveUnarchivedSafeIDs() throws {
        let data = Data(#"{"sessions":[{"id":"chat-a","title":"Garden","profile":"default","source":"gui","archived":false,"last_active":1800000000},{"id":"chat-a","profile":"default","source":"gui","archived":false,"last_active":1800000000},{"id":"old","profile":"default","source":"cli","archived":false,"last_active":1700000000},{"id":"archive","profile":"default","source":"desktop","archived":true,"last_active":1800000000},{"id":"worker","profile":"default","source":"cron","archived":false,"last_active":1800000000},{"id":"messaging","profile":"default","source":"telegram","archived":false,"last_active":1800000000},{"id":"../other","profile":"default","source":"gui","archived":false,"last_active":1800000000}]}"#.utf8)
        XCTAssertEqual(try FeedContextPolicy.catalog(data, profile: "default", now: now).map(\.id), ["chat-a"])
    }

    func testMainChatMustBeExactHiddenCanonicalOwnerAndLocalSourceMustBeProven() throws {
        let data = Data(#"{"id":"main-123","profile":"default","source":"local","created_source":"desktop","title":"Bot Chat","hidden":true,"archived":false,"last_active":1800000000}"#.utf8)
        XCTAssertEqual(try FeedContextPolicy.mainSession(data, key: "main-123", profile: "default", now: now)?.title, "Main chat")
        XCTAssertThrowsError(try FeedContextPolicy.mainSession(data, key: "main", profile: "default", now: now))
        XCTAssertThrowsError(try FeedContextPolicy.mainSession(data, key: "main-123", profile: "other", now: now))
        XCTAssertFalse(FeedContextPolicy.interactive(["source": "local"]))
        XCTAssertFalse(FeedContextPolicy.interactive(["source": "local", "created_source": "cron"]))
        XCTAssertTrue(FeedContextPolicy.interactive(["source": "local", "created_source": "desktop"]))
    }

    @MainActor
    func testTranscriptRequiresExactSessionAndProfile() throws {
        let data = Data(#"{"session_id":"chat-a","profile":"default","messages":[]}"#.utf8)
        XCTAssertThrowsError(try FeedContextPolicy.evidence(data, session: "chat", profile: "default", now: now))
        XCTAssertThrowsError(try FeedContextPolicy.evidence(data, session: "chat-a", profile: "other", now: now))
        XCTAssertTrue(try FeedContextPolicy.evidence(data, session: "chat-a", profile: "default", now: now).isEmpty)
    }

    @MainActor
    func testIgnoresToolAssistantHiddenAndCredentialMessages() throws {
        let data = Data(#"{"session_id":"chat-a","profile":"default","messages":[{"role":"assistant","messageId":"m1","content":"Flowers and gardens","timestamp":1800000000},{"role":"tool","messageId":"m2","content":"Flowers and gardens","timestamp":1800000000},{"role":"user","display_kind":"hidden","messageId":"m3","content":"Flowers and gardens","timestamp":1800000000},{"role":"user","messageId":"m4","content":"My password is a garden","timestamp":1800000000},{"role":"user","messageId":"m5","content":"Flowers and gardens","timestamp":1700000000},{"role":"user","content":"Flowers and gardens","timestamp":1800000000}]}"#.utf8)
        XCTAssertTrue(try FeedContextPolicy.evidence(data, session: "chat-a", profile: "default", now: now).isEmpty)
    }

    func testConservativeTextFilter() {
        for text in ["My API key is private", "https://example.com", "name@example.com", "Use password abc", "123456789", "/command"] {
            XCTAssertFalse(FeedContextPolicy.eligibleText(text))
            XCTAssertTrue(FeedContextPolicy.terms(text).isEmpty)
        }
        XCTAssertTrue(FeedContextPolicy.eligibleText("I want to learn about gardening and music."))
        XCTAssertFalse(FeedContextPolicy.validID(".."))
        XCTAssertFalse(FeedContextPolicy.validID("chat/another"))
        XCTAssertTrue(FeedContextPolicy.validID("20261216_123456_abcd"))
    }

    func testInterestRankingRequiresDistinctEvidenceAndRebuildRemovesOldTopics() {
        let first = FeedContextEvidence(source: FeedSource(kind: .conversation, recordID: "a", messageID: "1"),
                                        timestamp: now, revision: "a", terms: ["gardening", "music", "gardening"])
        let second = FeedContextEvidence(source: FeedSource(kind: .conversation, recordID: "b", messageID: "2"),
                                         timestamp: now, revision: "b", terms: ["gardening"])
        let index = FeedContextIndex.build([first, first, second], now: now)
        XCTAssertEqual(index.evidence.count, 2)
        XCTAssertEqual(index.topics.map(\.term), ["gardening"])
        XCTAssertEqual(index.topics[0].sources.count, 2)
        XCTAssertTrue(FeedContextIndex.build([first], now: now).topics.isEmpty)
    }

    #if DEBUG
    @MainActor
    func testConsentIsScopedAndRevocationRemovesDerivedPosts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let connection = HermesConnection(loadSavedServer: false)
        var record = StoredHermesServer(address: "https://one.example", username: "test", password: "",
                                        installID: "one", version: nil, profile: "default")
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let owner = try XCTUnwrap(FeedOwner(record))
        let store = FeedStore(disk: disk)
        store.activate(scope)
        XCTAssertTrue(try disk.load(owner).preferences.useConversationContext)
        XCTAssertTrue(store.setConversationConsent(false, scope: scope, connection: connection))
        XCTAssertFalse(try disk.load(owner).preferences.useConversationContext)
        XCTAssertTrue(store.setConversationConsent(true, scope: scope, connection: connection))
        XCTAssertTrue(try disk.load(owner).preferences.useConversationContext)
        var value = try disk.load(owner)
        value.preferences.selectedContextSessions = ["chat-a"]
        let edition = FeedEdition(id: UUID(), slot: .manual, timeZoneID: "UTC", createdAt: now,
                                  mode: .deterministic, modelIdentifier: nil, idempotencyKey: "test")
        value.editions = [edition]
        value.posts = [FeedPost(id: UUID(), editionID: edition.id, headline: "Fixture", body: "Fixture",
                                postedAt: now, category: .interest,
                                sources: [FeedSource(kind: .conversation, recordID: "chat-a", messageID: "1")],
                                why: "Fixture", reaction: nil, dismissedAt: nil)]
        try disk.save(value, for: owner)
        store.activate(scope)
        XCTAssertTrue(store.setConversationConsent(false, scope: scope, connection: connection))
        let revoked = try disk.load(owner)
        XCTAssertFalse(revoked.preferences.useConversationContext)
        XCTAssertEqual(revoked.preferences.selectedContextSessions, [])
        XCTAssertTrue(revoked.posts.isEmpty)
        XCTAssertNil(store.contextIndex)
        record.profile = "other"
        connection.configureForOutboxTest(record, connected: true)
        XCTAssertFalse(store.setConversationConsent(true, scope: scope, connection: connection))
        XCTAssertFalse(try disk.load(owner).preferences.useConversationContext)
    }
    #endif
}
