import XCTest
@testable import Hermes

final class FeedStorageTests: XCTestCase {
    private func server(address: String = "https://one.example", username: String = "alice",
                        installID: String? = "installation-a", profile: String = "default") -> StoredHermesServer {
        StoredHermesServer(address: address, username: username, password: "test-password",
                           installID: installID, version: nil, profile: profile)
    }

    private func disk() -> FeedDisk {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return FeedDisk(directory: directory)
    }

    private func sample(_ owner: FeedOwner) -> FeedSnapshot {
        var value = FeedSnapshot(owner: owner)
        let edition = FeedEdition(id: UUID(), slot: .manual, timeZoneID: "Europe/Amsterdam",
                                  createdAt: Date(timeIntervalSince1970: 100), mode: .deterministic,
                                  modelIdentifier: nil, idempotencyKey: "test-edition")
        value.editions = [edition]
        value.posts = [FeedPost(id: UUID(), editionID: edition.id, headline: "Fixture title",
                                body: "Fixture content", postedAt: edition.createdAt, category: .task,
                                sources: [FeedSource(kind: .task, recordID: "fixture-task", messageID: nil)],
                                why: "Fixture rationale", reaction: nil, dismissedAt: nil)]
        return value
    }

    func testEditionGroupsKeepStableOrderAndOnlyIncludeVisiblePosts() throws {
        let server = StoredHermesServer(address: "https://one.example", username: "test", password: "",
                                        installID: "one", version: nil, profile: "default")
        var value = FeedSnapshot(owner: try XCTUnwrap(FeedOwner(server)))
        let earlier = Date(timeIntervalSince1970: 100)
        let later = earlier.addingTimeInterval(60)
        let first = FeedEdition(id: UUID(), slot: .morning, timeZoneID: "UTC", createdAt: earlier,
                                mode: .deterministic, modelIdentifier: nil, idempotencyKey: "first")
        let second = FeedEdition(id: UUID(), slot: .midday, timeZoneID: "UTC", createdAt: later,
                                 mode: .deterministic, modelIdentifier: nil, idempotencyKey: "second")
        let empty = FeedEdition(id: UUID(), slot: .evening, timeZoneID: "UTC", createdAt: later.addingTimeInterval(60),
                                mode: .deterministic, modelIdentifier: nil, idempotencyKey: "empty")
        func post(_ edition: FeedEdition, hidden: Bool = false) -> FeedPost {
            FeedPost(id: UUID(), editionID: edition.id, headline: "Fixture", body: "Fixture",
                     postedAt: edition.createdAt, category: .task,
                     sources: [FeedSource(kind: .task, recordID: "fixture-task", messageID: nil)],
                     why: "Fixture", reaction: nil, dismissedAt: hidden ? later : nil)
        }
        let olderPost = post(first)
        let newerPost = post(second)
        value.editions = [first, empty, second]
        value.posts = [olderPost, post(empty, hidden: true), newerPost]
        let groups = value.groups(for: value.visiblePosts)
        XCTAssertEqual(groups.map(\.id), [second.id, first.id])
        XCTAssertEqual(groups.flatMap(\.posts).map(\.id), [newerPost.id, olderPost.id])
        XCTAssertTrue(value.groups(for: []).isEmpty)
    }

    func testFreshOwnerStartsEmptyAndPersonalizationIsOn() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let value = try disk().load(owner)
        XCTAssertTrue(value.posts.isEmpty)
        XCTAssertTrue(value.editions.isEmpty)
        XCTAssertTrue(value.preferences.useConversationContext)
        XCTAssertNil(value.preferences.selectedContextSessions)
        XCTAssertTrue(value.preferences.hasContextSources)
        XCTAssertNotNil(value.preferences.automaticEditionsEnabledAt)
        XCTAssertEqual(value.generation.status, .idle)
        XCTAssertNil(FeedOwner(server(installID: nil)))
        XCTAssertNil(FeedOwner(server(installID: "")))
    }

    func testLegacyFeedDefaultMigratesButExplicitOptOutSurvives() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let storage = disk()
        var legacy = FeedSnapshot(owner: owner)
        legacy.preferences.useConversationContext = false
        legacy.preferences.automaticEditionsEnabledAt = nil
        try storage.save(legacy, for: owner)
        XCTAssertTrue(try storage.load(owner).preferences.useConversationContext)
        XCTAssertNotNil(try storage.load(owner).preferences.automaticEditionsEnabledAt)
        legacy.preferences.selectedContextSessions = []
        try storage.save(legacy, for: owner)
        XCTAssertFalse(try storage.load(owner).preferences.useConversationContext)
        XCTAssertNil(try storage.load(owner).preferences.automaticEditionsEnabledAt)
        legacy.preferences.selectedContextSessions = nil
        legacy.preferences.updatedAt = Date(timeIntervalSince1970: 123)
        try storage.save(legacy, for: owner)
        XCTAssertFalse(try storage.load(owner).preferences.useConversationContext)
        XCTAssertNil(try storage.load(owner).preferences.automaticEditionsEnabledAt)
    }

    func testRoundTripPreservesStableIDsInstructionsAndFeedbackWithoutCredentials() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let storage = disk()
        var value = sample(owner)
        value.preferences.instructions = "Follow my projects."
        value.posts[0].reaction = .like
        value.posts[0].dismissedAt = Date(timeIntervalSince1970: 101)
        try storage.save(value, for: owner)
        let reopened = FeedDisk(directory: storage.directory)
        XCTAssertEqual(try reopened.load(owner), value)
        XCTAssertTrue(try reopened.load(owner).visiblePosts.isEmpty)
        let bytes = try Data(contentsOf: storage.file(for: owner))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("test-password"))
    }

    func testSameProfileNameCannotReadOtherServerAccountOrInstallation() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let storage = disk()
        try storage.save(sample(owner), for: owner)
        let others = [server(address: "https://two.example"), server(username: "bob"),
                      server(installID: "installation-b"), server(profile: "second")]
        for other in others {
            let otherOwner = try XCTUnwrap(FeedOwner(other))
            XCTAssertNotEqual(storage.file(for: owner), storage.file(for: otherOwner))
            XCTAssertTrue(try storage.load(otherOwner).posts.isEmpty)
        }
    }

    func testRejectsMisplacedEnvelopeAndInvalidEditionReferences() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let other = try XCTUnwrap(FeedOwner(server(profile: "second")))
        let storage = disk()
        let value = sample(owner)
        XCTAssertThrowsError(try storage.save(value, for: other))
        try storage.save(value, for: owner)
        try FileManager.default.copyItem(at: storage.file(for: owner), to: storage.file(for: other))
        XCTAssertThrowsError(try storage.load(other))
        var invalid = value
        invalid.editions = []
        XCTAssertThrowsError(try storage.save(invalid, for: owner))
        XCTAssertEqual(try storage.load(owner), value)
    }

    func testRejectsDuplicateEditionsAndUnknownSchema() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let storage = disk()
        var value = sample(owner)
        value.editions.append(value.editions[0])
        XCTAssertThrowsError(try storage.save(value, for: owner))
        value = sample(owner)
        value.version += 1
        XCTAssertThrowsError(try storage.save(value, for: owner))
    }

    func testCorruptFileIsNotSilentlyReplaced() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let storage = disk()
        try storage.save(sample(owner), for: owner)
        let corrupt = Data("invalid json".utf8)
        try corrupt.write(to: storage.file(for: owner), options: .atomic)
        XCTAssertThrowsError(try storage.load(owner))
        XCTAssertEqual(try Data(contentsOf: storage.file(for: owner)), corrupt)
    }

    func testServerRemovalClearsAllItsProfilesWithoutDeletingOtherServers() throws {
        let first = try XCTUnwrap(FeedOwner(server()))
        let second = try XCTUnwrap(FeedOwner(server(profile: "second")))
        let other = try XCTUnwrap(FeedOwner(server(address: "https://two.example")))
        let storage = disk()
        for owner in [first, second, other] { try storage.save(sample(owner), for: owner) }
        try storage.removeServer(first.account.address)
        try storage.removeServer(first.account.address)
        XCTAssertTrue(try storage.load(first).posts.isEmpty)
        XCTAssertTrue(try storage.load(second).posts.isEmpty)
        XCTAssertEqual(try storage.load(other).posts.count, 1)
    }

    #if DEBUG
    @MainActor
    func testStoreRejectsStaleWritesAndRestoresOwnerSpecificPreferences() throws {
        let storage = disk()
        let connection = HermesConnection(loadSavedServer: false)
        let first = server()
        connection.configureForOutboxTest(first, connected: true)
        let firstScope = try XCTUnwrap(CocoSettingsScope(connection))
        let owner = try XCTUnwrap(FeedOwner(first))
        let value = sample(owner)
        try storage.save(value, for: owner)
        let store = FeedStore(disk: storage)
        store.activate(firstScope)
        XCTAssertTrue(store.saveInstructions("First profile only", scope: firstScope, connection: connection))
        let post = value.posts[0].id
        store.toggleLike(post, scope: firstScope, connection: connection)
        XCTAssertEqual(try storage.load(owner).posts[0].reaction, .like)
        connection.configureForOutboxTest(server(profile: "second"), connected: true)
        let next = try XCTUnwrap(CocoSettingsScope(connection))
        XCTAssertNil(store.visible(next))
        XCTAssertFalse(store.saveInstructions("Wrong owner", scope: firstScope, connection: connection))
        store.dismiss(post, scope: firstScope, connection: connection)
        XCTAssertNil(try storage.load(owner).posts[0].dismissedAt)
        store.activate(next)
        XCTAssertEqual(store.visible(next)?.preferences.instructions, FeedPreferences.defaultInstructions)
        XCTAssertTrue(store.visible(next)?.posts.isEmpty == true)
        connection.configureForOutboxTest(first, connected: true)
        let restored = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(restored)
        XCTAssertEqual(store.visible(restored)?.preferences.instructions, "First profile only")
        XCTAssertFalse(store.saveInstructions("Stale generation", scope: firstScope, connection: connection))
        store.dismiss(post, scope: restored, connection: connection)
        XCTAssertTrue(try storage.load(owner).visiblePosts.isEmpty)
        store.activate(nil)
        XCTAssertNil(store.snapshot)
        XCTAssertNil(store.visible(restored))
    }

    @MainActor
    func testInterruptedGenerationRecoversWithoutDiscardingPreviousPosts() throws {
        let storage = disk()
        let connection = HermesConnection(loadSavedServer: false)
        let record = server()
        let owner = try XCTUnwrap(FeedOwner(record))
        var value = sample(owner)
        value.generation.status = .generating
        value.generation.runID = UUID()
        try storage.save(value, for: owner)
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let store = FeedStore(disk: storage)
        store.activate(scope)
        XCTAssertEqual(store.visible(scope)?.generation.status, .failed)
        XCTAssertNil(store.visible(scope)?.generation.runID)
        XCTAssertEqual(store.visible(scope)?.posts, value.posts)
        XCTAssertEqual(try storage.load(owner).generation.status, .failed)
    }
    #endif
}
