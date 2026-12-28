import XCTest
@testable import Hermes

final class FeedGenerationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func evidence(_ id: String, revision: String = "r1", terms: [String] = ["gardening"]) -> FeedContextEvidence {
        FeedContextEvidence(source: FeedSource(kind: .conversation, recordID: "chat-a", messageID: id),
                            timestamp: now, revision: revision, terms: terms)
    }

    private func candidates() -> [FeedCandidate] {
        FeedGenerationPlan.candidates(FeedContextIndex.build([evidence("1"), evidence("2")], now: now))
    }

    private func edition(key: String = "key", mode: FeedEdition.Mode = .deterministic) -> FeedEdition {
        FeedEdition(id: UUID(), slot: .manual, timeZoneID: "UTC", createdAt: now, mode: mode,
                    modelIdentifier: mode == .onDevice ? "apple-system-language-model" : nil,
                    idempotencyKey: key)
    }

    func testCandidatesRequireRecurringEvidenceAndBoundEditionSize() {
        let terms = ["gardening", "music", "painting", "photography", "reading"]
        let index = FeedContextIndex.build([evidence("1", terms: terms), evidence("2", terms: terms)], now: now)
        let candidates = FeedGenerationPlan.candidates(index)
        XCTAssertEqual(candidates.count, FeedGenerationPlan.maxPosts)
        XCTAssertTrue(candidates.allSatisfy { $0.revisions.count == 2 })
        XCTAssertTrue(FeedGenerationPlan.candidates(FeedContextIndex.build([evidence("1")], now: now)).isEmpty)
    }

    func testIdempotencyKeyIsStableButChangesWithEvidenceOrInstructions() throws {
        let first = candidates()
        let reverse = first.map { FeedCandidate(topic: $0.topic, revisions: Array($0.revisions.reversed())) }
        let key = try FeedGenerationPlan.key(first, instructions: "concise")
        XCTAssertEqual(try FeedGenerationPlan.key(reverse, instructions: "concise"), key)
        XCTAssertNotEqual(try FeedGenerationPlan.key(first, instructions: "detailed"), key)
        let edited = FeedGenerationPlan.candidates(FeedContextIndex.build([evidence("1", revision: "edited"), evidence("2")], now: now))
        XCTAssertNotEqual(try FeedGenerationPlan.key(edited, instructions: "concise"), key)
    }

    func testModelOutputMustReferenceKnownTopicAndContainOneValidQuestion() {
        let topics = candidates()
        let good = FeedQuestionDraft(topicIndex: 0, question: "What aspect of gardening would you like to explore?")
        XCTAssertEqual(FeedGenerationPlan.validated([good], candidates: topics), [0: good.question])
        for bad in [
            FeedQuestionDraft(topicIndex: 99, question: good.question),
            FeedQuestionDraft(topicIndex: 0, question: "This gardening method always works."),
            FeedQuestionDraft(topicIndex: 0, question: "What is music history?"),
            FeedQuestionDraft(topicIndex: 0, question: "See https://example.com for gardening?"),
            FeedQuestionDraft(topicIndex: 0, question: "What is gardening? Is it good?")
        ] {
            XCTAssertNil(FeedGenerationPlan.validated([bad], candidates: topics))
        }
        XCTAssertNil(FeedGenerationPlan.validated([good, good], candidates: topics))
        XCTAssertNil(FeedGenerationPlan.validated([], candidates: topics))
    }

    func testDigestUsesOnlyVerifiedCountAndRetainsSourceRevisions() {
        let topics = candidates()
        let batch = edition()
        let posts = FeedGenerationPlan.posts(topics, questions: nil, edition: batch)
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts[0].headline, "Gardening: what's new")
        XCTAssertFalse(posts[0].body.contains("appeared in"))
        XCTAssertTrue(posts[0].body.contains("coming back to gardening"))
        XCTAssertEqual(posts[0].contextualAction?.kind, "research")
        XCTAssertEqual(posts[0].artworkID, "general")
        XCTAssertEqual(posts[0].sourceRevisions, topics[0].revisions)
        XCTAssertEqual(Set(posts[0].sources), Set(topics[0].revisions.map(\.source)))
        XCTAssertEqual(posts[0].postedAt, now)
    }

    func testModelQuestionIsClearlySeparatedFromGroundedFact() {
        let posts = FeedGenerationPlan.posts(candidates(), questions: [0: "What could you explore next in gardening?"],
                                            edition: edition(mode: .onDevice))
        XCTAssertTrue(posts[0].body.contains("One angle to explore: What could you explore next in gardening?"))
        XCTAssertTrue(posts[0].why.contains("conversations you selected"))
    }

    func testSelectedSessionDetailRequiresExactIdentityAndEligibility() throws {
        let eligible = Data(#"{"id":"chat-a","profile":"default","source":"desktop","title":"Garden","hidden":false,"archived":false,"last_active":1800000000}"#.utf8)
        XCTAssertEqual(try FeedContextPolicy.selectedSession(eligible, key: "chat-a", profile: "default", now: now)?.title, "Garden")
        XCTAssertThrowsError(try FeedContextPolicy.selectedSession(eligible, key: "chat", profile: "default", now: now))
        XCTAssertThrowsError(try FeedContextPolicy.selectedSession(eligible, key: "chat-a", profile: "other", now: now))
        let archived = Data(#"{"id":"chat-a","profile":"default","source":"desktop","title":"Garden","hidden":false,"archived":true,"last_active":1800000000}"#.utf8)
        XCTAssertNil(try FeedContextPolicy.selectedSession(archived, key: "chat-a", profile: "default", now: now))
    }

    func testMissingOrEditedSourceInvalidatesPost() {
        let post = FeedGenerationPlan.posts(candidates(), questions: nil, edition: edition())[0]
        XCTAssertTrue(FeedContextIndex.build([evidence("1"), evidence("2")], now: now).validates(post))
        XCTAssertFalse(FeedContextIndex.build([evidence("1")], now: now).validates(post))
        XCTAssertFalse(FeedContextIndex.build([evidence("1", revision: "edited"), evidence("2")], now: now).validates(post))
        var legacy = post
        legacy.sourceRevisions = nil
        XCTAssertFalse(FeedContextIndex.build([evidence("1"), evidence("2")], now: now).validates(legacy))
    }

    func testCommitRejectsStaleRunChangedPreferencesAndDuplicateEdition() throws {
        let server = StoredHermesServer(address: "https://one.example", username: "test", password: "",
                                        installID: "one", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        var snapshot = FeedSnapshot(owner: owner)
        snapshot.preferences.useConversationContext = true
        snapshot.preferences.selectedContextSessions = ["chat-a"]
        let prefs = snapshot.preferences
        let run = UUID()
        snapshot.generation.runID = run
        snapshot.generation.status = .generating
        let batch = edition()
        let posts = FeedGenerationPlan.posts(candidates(), questions: nil, edition: batch)
        let before = snapshot
        XCTAssertThrowsError(try FeedGenerationPlan.commit(batch, posts: posts, run: UUID(), preferences: prefs, note: nil, into: &snapshot))
        XCTAssertEqual(snapshot, before)
        var changed = prefs
        changed.instructions = "different"
        XCTAssertThrowsError(try FeedGenerationPlan.commit(batch, posts: posts, run: run, preferences: changed, note: nil, into: &snapshot))
        XCTAssertEqual(snapshot, before)
        try FeedGenerationPlan.commit(batch, posts: posts, run: run, preferences: prefs, note: nil, into: &snapshot)
        XCTAssertEqual(snapshot.editions, [batch])
        XCTAssertEqual(snapshot.posts, posts)
        XCTAssertNil(snapshot.generation.runID)
        XCTAssertEqual(snapshot.generation.status, .ready)
        XCTAssertEqual(snapshot.generation.lastCompletedAt, now)
        try snapshot.validate(for: owner)
        snapshot.generation.status = .generating
        snapshot.generation.runID = run
        XCTAssertThrowsError(try FeedGenerationPlan.commit(batch, posts: posts, run: run, preferences: prefs, note: nil, into: &snapshot))
        XCTAssertEqual(snapshot.editions.count, 1)
    }

    func testAutomaticSelectionCommitRequiresVerifiedSourceRevisions() throws {
        let server = StoredHermesServer(address: "https://one.example", username: "test", password: "",
                                        installID: "one", version: nil, profile: "default")
        var snapshot = FeedSnapshot(owner: try XCTUnwrap(FeedOwner(server)))
        let prefs = snapshot.preferences
        let run = UUID()
        snapshot.generation.runID = run
        snapshot.generation.status = .generating
        let batch = edition()
        let posts = FeedGenerationPlan.posts(candidates(), questions: nil, edition: batch)
        let before = snapshot
        XCTAssertThrowsError(try FeedGenerationPlan.commit(batch, posts: posts, run: run, preferences: prefs, note: nil, into: &snapshot))
        XCTAssertThrowsError(try FeedGenerationPlan.commit(batch, posts: posts, run: run, preferences: prefs, note: nil,
            verifiedIndex: FeedContextIndex.build([evidence("1")], now: now), into: &snapshot))
        XCTAssertEqual(snapshot, before)
        try FeedGenerationPlan.commit(batch, posts: posts, run: run, preferences: prefs, note: nil,
            verifiedIndex: FeedContextIndex.build([evidence("1"), evidence("2")], now: now), into: &snapshot)
        XCTAssertEqual(snapshot.posts, posts)
    }

    #if DEBUG
    @MainActor
    func testStoredConversationPostNotExposedBeforeSourceVerification() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let server = StoredHermesServer(address: "https://one.example", username: "test", password: "",
                                        installID: "one", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        var value = FeedSnapshot(owner: owner)
        value.preferences.useConversationContext = true
        value.preferences.selectedContextSessions = ["chat-a"]
        let batch = edition()
        value.editions = [batch]
        value.posts = FeedGenerationPlan.posts(candidates(), questions: nil, edition: batch)
        try disk.save(value, for: owner)
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let store = FeedStore(disk: disk)
        store.activate(scope)
        XCTAssertEqual(store.visible(scope)?.posts.count, 1)
        XCTAssertTrue(store.visiblePosts(scope).isEmpty)
    }
    #endif
}
