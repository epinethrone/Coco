import UIKit
import XCTest
@testable import Hermes

final class FeedHostProjectionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func owner(_ installation: String = "fixture-a") throws -> FeedOwner {
        try XCTUnwrap(FeedOwner(StoredHermesServer(address: "https://fixture.invalid",
            username: "fixture", password: "", installID: installation, version: nil, profile: "default")))
    }

    private func edition(_ slot: FeedEdition.Slot = .morning, date: Date? = nil) -> FeedEdition {
        let id = UUID()
        return FeedEdition(id: id, slot: slot, timeZoneID: "UTC", createdAt: date ?? now,
                           mode: .host, modelIdentifier: nil, idempotencyKey: id.uuidString,
                           hostTitle: slot == .manual ? "New developments" : nil)
    }

    private func post(_ key: String, category: FeedHostCategory, edition: FeedEdition,
                      title: String, body: String, sourceID: String? = nil,
                      score: Double = 0.8, noveltyKey: String? = nil) -> FeedPost {
        let source = FeedHostSource(id: sourceID ?? "source-" + key, category: category.rawValue,
            revision: "fixture-r1", title: "Synthetic " + category.title, observedAt: now,
            excerpt: body, url: nil)
        let attachment = FeedHostAttachment(id: "preview-" + key, kind: category == .calendar ? .calendar : .document,
            sourceID: source.id, title: title, subtitle: body, date: category == .calendar ? now : nil, location: nil)
        let details = FeedHostDetails(hostID: key, revision: 1, origin: .source, category: category,
            noveltyKey: noveltyKey ?? key, relevance: score, urgency: 0.5,
            sources: [source], attachments: [attachment])
        return FeedPost(id: UUID(), editionID: edition.id, headline: title, body: body,
            postedAt: edition.createdAt, category: .update, sources: [source.reference],
            why: "Verified synthetic evidence for this profile.",
            sourceRevisions: [FeedEvidenceRevision(source: source.reference, revision: source.revision)],
            hostDetails: details)
    }

    private var status: FeedHostStatus { FeedHostStatus(phase: .ready, nextRun: now.addingTimeInterval(3600), lastEdition: now) }

    private func page(_ owner: FeedOwner, editions: [FeedEdition], posts: [FeedPost],
                      from: Int64 = 0, to: Int64 = 1, cursor: String? = nil,
                      next: String? = nil, revoked: Set<String> = [],
                      removed: Set<String> = [], kind: FeedHostPage.Kind = .delta,
                      version: Int = FeedHostPage.projectionVersion) -> FeedHostPage {
        FeedHostPage(version: version, owner: owner, kind: kind, baseWatermark: from,
                     watermark: to, requestedCursor: cursor, nextCursor: next,
                     editions: editions, posts: posts, revokedSourceIDs: revoked,
                     removedPostIDs: removed, status: status)
    }

    func testVersionedProjectionFixtureSupportsAllFeedFamiliesWithoutThreePostCeiling() throws {
        let owner = try owner()
        let batch = edition()
        let records: [(FeedHostCategory, String, String)] = [
            (.briefing, "Morning briefing", "Two tasks are due before the workshop."),
            (.news, "New library grant", "The public notice opens applications on Monday."),
            (.email, "Workshop venue confirmed", "The organizer confirmed Room 4."),
            (.messaging, "Team handoff", "The design group sent the final brief."),
            (.calendar, "Planning session", "The calendar confirms the review."),
            (.project, "Release candidate", "The project tracker records successful review."),
            (.vault, "Research notes", "The archive includes the original experiment."),
            (.agentFinding, "Research result", "The agent found the published methodology."),
            (.opportunity, "Application window", "The verified notice lists a Friday deadline."),
            (.goal, "Milestone reached", "The tracker records the confirmed first milestone."),
            (.recommendation, "Reading recommendation", "The catalog contains a relevant new title.")
        ]
        let posts = records.enumerated().map { index, record in
            post("item-\(index)", category: record.0, edition: batch, title: record.1, body: record.2)
        }
        let fixture = page(owner, editions: [batch], posts: posts)
        let decoded = try JSONDecoder().decode(FeedHostPage.self, from: JSONEncoder().encode(fixture))
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(decoded, to: &snapshot, receivedAt: now)
        XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).count, records.count)
        XCTAssertEqual(Set(FeedHostProjection.visiblePosts(snapshot).compactMap { $0.hostDetails?.category }),
                       Set(records.map { $0.0 }))
        XCTAssertEqual(snapshot.hostSync?.watermark, 1)
        XCTAssertEqual(snapshot.hostSync?.status.nextRun, status.nextRun)
    }

    func testTransientContentRidesThePageButNeverEntersTheSnapshot() throws {
        let owner = try owner()
        let edition = edition()
        let transientPost = post("transient-1", category: .briefing, edition: edition,
                                 title: "Online-only post", body: "Renders only while the host is verified.")
        let page = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner, kind: .delta,
                                baseWatermark: 0, watermark: 1, requestedCursor: nil, nextCursor: nil,
                                editions: [], posts: [], revokedSourceIDs: [], removedPostIDs: [],
                                status: status, leaseSeconds: nil,
                                transientEditions: [edition], transientPosts: [transientPost])
        let decoded = try JSONDecoder().decode(FeedHostPage.self, from: JSONEncoder().encode(page))
        XCTAssertEqual(decoded.transientPosts.map(\.id), [transientPost.id])
        XCTAssertEqual(decoded.transientEditions.map(\.id), [edition.id])
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(decoded, to: &snapshot, receivedAt: now)
        // The persisted projection must not contain the online-only content.
        XCTAssertTrue(snapshot.posts.isEmpty)
        XCTAssertTrue(snapshot.editions.isEmpty)
        XCTAssertEqual(snapshot.hostSync?.watermark, 1)
    }

    func testTransientContentAccumulatesAcrossWatermarkAdvancesUntilRevoked() throws {
        let editionA = edition()
        let editionB = edition()
        let postA = post("transient-a", category: .briefing, edition: editionA,
                         title: "First online post", body: "Must survive later pages.")
        let postB = post("transient-b", category: .briefing, edition: editionB,
                         title: "Second online post", body: "Arrives with a later watermark.")
        var editions: [FeedEdition] = []
        var posts: [FeedPost] = []
        // Page at watermark 1 carries A; the page at watermark 2 carries only B.
        FeedHostProjection.mergeTransient(editions: [editionA], posts: [postA], into: &editions, posts: &posts)
        FeedHostProjection.mergeTransient(editions: [editionB], posts: [postB], into: &editions, posts: &posts)
        XCTAssertEqual(Set(editions.map(\.id)), Set([editionA.id, editionB.id]))
        XCTAssertEqual(Set(posts.map(\.id)), Set([postA.id, postB.id]))
        // Re-delivery of the same content does not duplicate it.
        FeedHostProjection.mergeTransient(editions: [editionA], posts: [postA], into: &editions, posts: &posts)
        XCTAssertEqual(editions.count, 2)
        XCTAssertEqual(posts.count, 2)
        // Only an explicit revocation drops an accumulated post.
        FeedHostProjection.mergeTransient(editions: [], posts: [], into: &editions, posts: &posts,
                                          removedPostIDs: [postA.hostDetails!.hostID])
        XCTAssertEqual(posts.map(\.id), [postB.id])
        XCTAssertEqual(editions.map(\.id), [editionA.id, editionB.id])
    }

    func testPersistedAndTransientPostsAreSeparatedByOfflinePermission() throws {
        let owner = try owner()
        let edition = edition()
        let persisted = post("persisted-1", category: .briefing, edition: edition,
                             title: "Offline-safe post", body: "Persisted and cached.")
        let transient = post("transient-2", category: .briefing, edition: edition,
                             title: "Online-only post", body: "Never persisted.")
        let page = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner, kind: .delta,
                                baseWatermark: 0, watermark: 1, requestedCursor: nil, nextCursor: nil,
                                editions: [edition], posts: [persisted], revokedSourceIDs: [],
                                removedPostIDs: [], status: status, leaseSeconds: nil,
                                transientEditions: [edition], transientPosts: [transient])
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page, to: &snapshot, receivedAt: now)
        XCTAssertEqual(snapshot.posts.map(\.id), [persisted.id])
        XCTAssertEqual(snapshot.editions.map(\.id), [edition.id])
        XCTAssertEqual(page.transientPosts.map(\.id), [transient.id])
    }

    func testReadRetryIsMonotonicBoundedAndInterruptionDoesNotConsumeBudget() {
        var retry = FeedReadRetry()
        XCTAssertTrue(retry.permits(now: 0, force: false))
        retry.begin(now: 10)
        retry.interrupted(now: 11)
        XCTAssertEqual(retry.failures, 0)
        XCTAssertTrue(retry.permits(now: 11, force: false))
        retry.fail(.offline, now: 20)
        XCTAssertFalse(retry.permits(now: 79, force: false))
        XCTAssertTrue(retry.permits(now: 80, force: false))
        retry.interrupted(now: 30)
        XCTAssertEqual(retry.failures, 1)
        for _ in 0..<20 { retry.fail(.temporarilyUnavailable, now: 100) }
        XCTAssertEqual(retry.failures, 4)
        XCTAssertEqual(retry.nextAttempt, 700)
        retry.fail(.authorizationRequired, now: 100)
        XCTAssertFalse(retry.permits(now: 10000, force: false))
        XCTAssertTrue(retry.permits(now: 10000, force: true))
        retry.succeed(now: 10000)
        XCTAssertEqual(retry.failures, 0)
        XCTAssertFalse(retry.automaticBlocked)
    }

    func testHistoryCycleRejectedAndHistoryDoesNotRenewLiveFreshness() throws {
        let owner = try owner()
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [], posts: [], next: "A"),
                                     to: &snapshot, receivedAt: now)
        let later = now.addingTimeInterval(300)
        try FeedHostProjection.apply(page(owner, editions: [], posts: [], from: 1, to: 1,
                                          cursor: "A", next: "B", kind: .history),
                                     to: &snapshot, receivedAt: later)
        XCTAssertEqual(snapshot.hostSync?.lastSyncedAt, now)
        let checkpoint = snapshot
        XCTAssertThrowsError(try FeedHostProjection.apply(page(owner, editions: [], posts: [],
            from: 1, to: 1, cursor: "B", next: "A", kind: .history), to: &snapshot, receivedAt: later))
        XCTAssertEqual(snapshot, checkpoint)
    }

    func testValidRevocationCanPurgeMalformedDeltaWithoutAdvancingCheckpoint() throws {
        let owner = try owner()
        let batch = edition(.manual)
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [item]),
                                     to: &snapshot, receivedAt: now)
        var malformed = item
        malformed.sourceRevisions = []
        let delta = page(owner, editions: [], posts: [malformed], from: 1, to: 2,
                         revoked: ["source-a"])
        XCTAssertThrowsError(try FeedHostProjection.apply(delta, to: &snapshot, receivedAt: now))
        try FeedHostProjection.applyRevocationsOnly(delta, to: &snapshot)
        XCTAssertTrue(snapshot.posts.isEmpty)
        XCTAssertNil(snapshot.editions.first?.hostTitle)
        XCTAssertEqual(snapshot.hostSync?.watermark, 1)
        XCTAssertEqual(snapshot.hostSync?.lastSyncedAt, now)
        XCTAssertEqual(snapshot.hostSync?.revokedSourceIDs, ["source-a"])
        // Corrected replay must not resurrect content or fail on redacted title.
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [item],
                                          from: 1, to: 2, revoked: ["source-a"]),
                                     to: &snapshot, receivedAt: now)
        XCTAssertTrue(snapshot.posts.isEmpty)
        XCTAssertNil(snapshot.editions.first?.hostTitle)
        XCTAssertEqual(snapshot.hostSync?.watermark, 2)
    }

    func testImpressionQualificationRequiresForegroundThresholdAndDuration() {
        XCTAssertFalse(FeedImpressionQualification.qualifies(visibleFraction: 0.49, milliseconds: 3000, foreground: true))
        XCTAssertFalse(FeedImpressionQualification.qualifies(visibleFraction: 1, milliseconds: 999, foreground: true))
        XCTAssertFalse(FeedImpressionQualification.qualifies(visibleFraction: 1, milliseconds: 3000, foreground: false))
        XCTAssertFalse(FeedImpressionQualification.qualifies(visibleFraction: .nan, milliseconds: 3000, foreground: true))
        XCTAssertTrue(FeedImpressionQualification.qualifies(visibleFraction: 0.5, milliseconds: 1000, foreground: true))
    }

    func testUnknownPresentationCategoryDecodesWithoutDroppingPage() throws {
        let owner = try owner()
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        let data = try JSONEncoder().encode(page(owner, editions: [batch], posts: [item]))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var posts = try XCTUnwrap(json["posts"] as? [[String: Any]])
        var details = try XCTUnwrap(posts[0]["hostDetails"] as? [String: Any])
        details["category"] = "future_topic"
        posts[0]["hostDetails"] = details
        json["posts"] = posts
        let decoded = try JSONDecoder().decode(FeedHostPage.self, from: JSONSerialization.data(withJSONObject: json))
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(decoded, to: &snapshot, receivedAt: now)
        XCTAssertEqual(snapshot.posts.first?.hostDetails?.category, .other)
        XCTAssertEqual(snapshot.posts.count, 1)
        XCTAssertThrowsError(try JSONDecoder().decode(FeedHostCategory.self, from: Data("42".utf8)))
    }

    func testCalendarPreviewUsesSourceZoneAndLabelsUnknownZone() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-02T00:30:00Z"))
        var attachment = FeedHostAttachment(id: "calendar", kind: .calendar, sourceID: "source",
                                            title: "Synthetic meeting", subtitle: nil, date: date, location: nil)
        attachment.timeZoneID = "America/Los_Angeles"
        let decoded = try JSONDecoder().decode(FeedHostAttachment.self, from: JSONEncoder().encode(attachment))
        XCTAssertEqual(decoded.calendarTimeZone.identifier, "America/Los_Angeles")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = decoded.calendarTimeZone
        XCTAssertEqual(calendar.component(.day, from: date), 1)
        XCTAssertEqual(calendar.component(.hour, from: date), 16)
        var style = Date.FormatStyle(date: .numeric, time: .shortened, locale: Locale(identifier: "en_US"))
        style.timeZone = decoded.calendarTimeZone
        XCTAssertEqual(decoded.calendarText(date, style: style), date.formatted(style))
        attachment.timeZoneID = nil
        XCTAssertTrue(attachment.calendarTimeZoneLabel.contains("unavailable"))
        XCTAssertEqual(attachment.calendarTimeZone.secondsFromGMT(for: date), 0)
        attachment.timeZoneID = "not-a-zone"
        XCTAssertFalse(attachment.valid)
    }

    func testEvictionPreservesWatermarkCursorAndRevocation() throws {
        let owner = try owner()
        let batch = edition()
        let records = (0...FeedHostProjection.maximumCachedPosts).map { index in
            post("item-\(index)", category: .email, edition: batch,
                 title: "Synthetic record \(index)", body: "The organizer confirmed a room.")
        }
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: records,
                                          to: 12, next: "older", revoked: ["revoked"]),
                                     to: &snapshot, receivedAt: now)
        XCTAssertEqual(snapshot.posts.count, FeedHostProjection.maximumCachedPosts)
        XCTAssertEqual(snapshot.hostSync?.watermark, 12)
        XCTAssertEqual(snapshot.hostSync?.historyCursor, "older")
        XCTAssertEqual(snapshot.hostSync?.revokedSourceIDs, ["revoked"])
        XCTAssertEqual(snapshot.hostSync?.historyCacheLimited, true)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        try disk.save(snapshot, for: owner)
        var reopened = try disk.load(owner)
        try FeedHostProjection.apply(page(owner, editions: [], posts: [], from: 12, to: 13),
                                     to: &reopened, receivedAt: now)
        XCTAssertEqual(reopened.hostSync?.watermark, 13)
        XCTAssertEqual(reopened.hostSync?.revokedSourceIDs, ["revoked"])
    }

    func testEmptyEditionIdentitySurvivesCacheCompaction() throws {
        let owner = try owner()
        let batch = edition()
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: []),
                                     to: &snapshot, receivedAt: now)
        XCTAssertEqual(snapshot.editions, [batch])
        let item = post("a", category: .project, edition: batch, title: "Update", body: "The review was approved.")
        try FeedHostProjection.apply(page(owner, editions: [], posts: [item], from: 1, to: 2),
                                     to: &snapshot, receivedAt: now)
        XCTAssertEqual(snapshot.posts, [item])
    }

    func testByteBudgetEvictionDoesNotRewindWatermark() throws {
        let owner = try owner()
        let batch = edition()
        let largeBody = String(repeating: "A verified synthetic observation. ", count: 650)
        let records = (0..<250).map { index in
            let short = post("large-\(index)", category: .project, edition: batch,
                             title: "Synthetic record \(index)", body: "A verified observation.")
            return FeedPost(id: short.id, editionID: short.editionID, headline: short.headline,
                            body: largeBody, postedAt: short.postedAt, category: short.category,
                            sources: short.sources, why: short.why, sourceRevisions: short.sourceRevisions,
                            hostDetails: short.hostDetails)
        }
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: records,
                                          to: 5, next: "older"), to: &snapshot, receivedAt: now)
        XCTAssertLessThan(snapshot.posts.count, records.count)
        XCTAssertGreaterThan(snapshot.posts.count, 0)
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(snapshot).count, FeedDisk.maximumBytes)
        XCTAssertEqual(snapshot.hostSync?.watermark, 5)
        XCTAssertEqual(snapshot.hostSync?.historyCursor, "older")
        XCTAssertEqual(snapshot.hostSync?.historyCacheLimited, true)
    }

    #if DEBUG
    @MainActor
    func testInteractionAdmissionRequiresCurrentVisibleRevisionAndDeduplicatesSession() throws {
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        let first = page(owner, editions: [batch], posts: [item])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = FeedRecordingInteractionSink()
        let store = FeedStore(disk: FeedDisk(directory: directory),
                              hostClient: FeedCountingHostClient(response: first), interactionSink: sink)
        store.activate(scope)
        XCTAssertTrue(store.applyHostPage(first, scope: scope, connection: connection))
        XCTAssertTrue(sink.events.isEmpty)
        let session = UUID()
        store.beginDisplaySession(session)
        store.recordImpression(item.id, revision: 1, session: session, visibleMilliseconds: 999, scope: scope, connection: connection)
        store.recordImpression(item.id, revision: 2, session: session, visibleMilliseconds: 2000, scope: scope, connection: connection)
        XCTAssertTrue(sink.events.isEmpty)
        for _ in 0..<2 {
            store.recordImpression(item.id, revision: 1, session: session, visibleMilliseconds: 1000, scope: scope, connection: connection)
        }
        XCTAssertEqual(sink.events.count, 1)
        XCTAssertTrue(store.react(item.id, reaction: .like, scope: scope, connection: connection))
        XCTAssertTrue(store.react(item.id, reaction: .like, scope: scope, connection: connection))
        XCTAssertTrue(store.dismiss(item.id, scope: scope, connection: connection))
        XCTAssertTrue(store.restore(item.id, scope: scope, connection: connection))
        XCTAssertEqual(sink.events.map(\.kind), [
            .impression(session: session, minimumVisibleFraction: 0.5, visibleMilliseconds: 1000),
            .feedback(reaction: .like, dismissed: false),
            .feedback(reaction: nil, dismissed: false),
            .feedback(reaction: nil, dismissed: true),
            .feedback(reaction: nil, dismissed: false)
        ])
        store.endDisplaySession()
        store.recordImpression(item.id, revision: 1, session: session, visibleMilliseconds: 2000, scope: scope, connection: connection)
        XCTAssertEqual(sink.events.count, 5)
    }

    @MainActor
    func testAuthorizationFailurePurgesSavedProjectionAndOfflineHidesWithoutLease() async throws {
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        let first = page(owner, editions: [batch], posts: [item])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let client = FeedCountingHostClient(response: first)
        let store = FeedStore(disk: disk, hostClient: client)
        store.activate(scope)
        XCTAssertTrue(store.applyHostPage(first, scope: scope, connection: connection))
        XCTAssertEqual(store.visiblePosts(scope).count, 1)
        client.failure = .offline
        let offline = try XCTUnwrap(store.refreshHost(scope: scope, connection: connection))
        await offline.value
        XCTAssertEqual(store.hostLoadState, .offline)
        XCTAssertTrue(store.visiblePosts(scope).isEmpty)
        XCTAssertNil(store.verifiedPost(item.id, scope: scope))
        XCTAssertEqual(try disk.load(owner).posts.count, 1)
        client.failure = .authorizationRequired
        let revoked = try XCTUnwrap(store.refreshHost(scope: scope, connection: connection))
        await revoked.value
        XCTAssertEqual(store.hostLoadState, .authorizationRequired)
        XCTAssertTrue(try disk.load(owner).posts.isEmpty)
        XCTAssertNil(try disk.load(owner).hostSync)
        XCTAssertNil(store.refreshHost(scope: scope, connection: connection, force: false))
    }

    @MainActor
    func testTransientRefreshFailurePreservesEditionWhileLeaseIsCurrent() async throws {
        // Pull-to-refresh failing transiently must not blank the
        // edition on screen while the signed display lease from the
        // last verified sync is still current.
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        var leased = page(owner, editions: [batch], posts: [item])
        leased.leaseSeconds = 900
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let client = FeedCountingHostClient(response: leased)
        let store = FeedStore(disk: FeedDisk(directory: directory), hostClient: client)
        store.activate(scope)
        let first = try XCTUnwrap(store.refreshHost(scope: scope, connection: connection))
        await first.value
        XCTAssertEqual(store.visiblePosts(scope).count, 1)
        client.failure = .offline
        let retry = try XCTUnwrap(store.refreshHost(scope: scope, connection: connection))
        await retry.value
        XCTAssertEqual(store.hostLoadState, .offline)
        XCTAssertEqual(store.visiblePosts(scope).count, 1,
                       "a transient refresh failure blanked the previous edition")
        XCTAssertNotNil(store.verifiedPost(item.id, scope: scope))
    }

    @MainActor
    func testTransientEditionSharingPersistedIDDoesNotCrashVisiblePosts() throws {
        // A later page re-sends an already-persisted edition as online-only
        // transient content. Its id collides with the persisted edition, so
        // visiblePosts must deduplicate by id instead of trapping.
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        let first = page(owner, editions: [batch], posts: [item])
        let second = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner, kind: .delta,
                                  baseWatermark: 1, watermark: 2, requestedCursor: nil, nextCursor: nil,
                                  editions: [], posts: [], revokedSourceIDs: [], removedPostIDs: [],
                                  status: status, leaseSeconds: nil,
                                  transientEditions: [batch], transientPosts: [])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let client = FeedCountingHostClient(response: second)
        let store = FeedStore(disk: disk, hostClient: client)
        store.activate(scope)
        XCTAssertTrue(store.applyHostPage(first, scope: scope, connection: connection))
        XCTAssertTrue(store.applyHostPage(second, scope: scope, connection: connection))
        XCTAssertEqual(store.visiblePosts(scope).count, 1)
    }

    @MainActor
    func testSuspensionFencesLateResponseWithoutErasingPersistedHistory() async throws {
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        let initial = page(owner, editions: [batch], posts: [item])
        let delta = page(owner, editions: [batch], posts: [item], from: 1, to: 2)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let client = FeedCountingHostClient(response: delta, delayed: true)
        let store = FeedStore(disk: disk, hostClient: client)
        store.activate(scope)
        XCTAssertTrue(store.applyHostPage(initial, scope: scope, connection: connection))
        let pending = try XCTUnwrap(store.refreshHost(scope: scope, connection: connection))
        for _ in 0..<100 where client.calls == 0 { await Task.yield() }
        guard client.calls == 1 else {
            pending.cancel()
            XCTFail("Client did not start")
            return
        }
        store.suspendAutomaticEdition(scope: scope, connection: connection)
        client.complete()
        await pending.value
        XCTAssertEqual(store.hostLoadState, .idle)
        XCTAssertNil(store.hostVerifiedScope)
        XCTAssertTrue(store.visiblePosts(scope).isEmpty)
        XCTAssertEqual(try disk.load(owner).posts, [item])
        XCTAssertEqual(try disk.load(owner).hostSync?.watermark, 1)
        let resumed = try XCTUnwrap(store.refreshHost(scope: scope, connection: connection, force: false))
        for _ in 0..<100 where client.calls < 2 { await Task.yield() }
        guard client.calls == 2 else {
            resumed.cancel()
            XCTFail("Resume did not start")
            return
        }
        client.complete()
        await resumed.value
        XCTAssertEqual(store.hostLoadState, .ready)
        XCTAssertEqual(store.visiblePosts(scope).count, 1)
        XCTAssertEqual(try disk.load(owner).hostSync?.watermark, 2)
    }

    @MainActor
    func testFeedbackDuringRefreshSurvivesReconciliation() async throws {
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        let initial = page(owner, editions: [batch], posts: [item])
        let delta = page(owner, editions: [batch], posts: [item], from: 1, to: 2)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let client = FeedCountingHostClient(response: delta, delayed: true)
        let store = FeedStore(disk: disk, hostClient: client)
        store.activate(scope)
        XCTAssertTrue(store.applyHostPage(initial, scope: scope, connection: connection))
        let pending = try XCTUnwrap(store.refreshHost(scope: scope, connection: connection))
        for _ in 0..<100 where client.calls == 0 { await Task.yield() }
        guard client.calls == 1 else {
            pending.cancel()
            XCTFail("Client did not start")
            return
        }
        XCTAssertTrue(store.react(item.id, reaction: .like, scope: scope, connection: connection))
        XCTAssertTrue(store.hostFeedbackNotAdmitted)
        client.complete()
        await pending.value
        XCTAssertEqual(store.hostLoadState, .ready)
        XCTAssertEqual(store.visiblePosts(scope).first?.reaction, .like)
        XCTAssertEqual(try disk.load(owner).hostSync?.watermark, 2)
        store.activate(scope)
        XCTAssertTrue(store.hostFeedbackNotAdmitted)
    }


    /// Cold launch after deletion + dismissal: the authoritative full
    /// projection reconciles the cache instead of purge-and-redeliver,
    /// so deleted posts stay deleted, dismissed online-only posts
    /// stay hidden until the host acknowledges, and reactions survive.
    @MainActor
    func testColdLaunchAfterDeletionAndDismissalShowsSameEdition() throws {
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil,
                                        profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let batch = edition()
        let onlineBatch = edition(.evening, date: now.addingTimeInterval(-3600))
        let kept = post("kept", category: .email, edition: batch,
                        title: "Kept post", body: "Still in the edition.")
        let deleted = post("deleted", category: .email, edition: batch,
                           title: "Deleted post", body: "Removed host-side while closed.")
        let online = post("online", category: .briefing, edition: onlineBatch,
                          title: "Online-only post", body: "Dismissed while warm.")
        let first = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner,
                                 kind: .delta, baseWatermark: 0, watermark: 1,
                                 requestedCursor: nil, nextCursor: nil,
                                 editions: [batch], posts: [kept, deleted],
                                 revokedSourceIDs: [], removedPostIDs: [], status: status,
                                 leaseSeconds: nil, transientEditions: [onlineBatch],
                                 transientPosts: [online])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let client = FeedCountingHostClient(response: first)
        let store = FeedStore(disk: disk, hostClient: client)
        store.activate(scope)
        XCTAssertTrue(store.applyHostPage(first, scope: scope, connection: connection))
        XCTAssertEqual(store.visiblePosts(scope).count, 3)
        XCTAssertTrue(store.dismiss(deleted.id, scope: scope, connection: connection))
        XCTAssertTrue(store.dismiss(online.id, scope: scope, connection: connection))
        XCTAssertTrue(store.react(kept.id, reaction: .like, scope: scope,
                                  connection: connection))
        XCTAssertEqual(store.visiblePosts(scope).map(\.id), [kept.id])

        // Cold launch: a fresh store over the same disk shows nothing
        // until sync, then reconciles to the full projection at the
        // same watermark. The host still delivers the online-only
        // post (dismissal unacknowledged); it must stay hidden.
        var full = page(owner, editions: [batch], posts: [kept], from: 1, to: 1)
        full.replacesProjection = true
        full.transientEditions = [onlineBatch]
        full.transientPosts = [online]
        let cold = FeedStore(disk: disk, hostClient: client)
        cold.activate(scope)
        XCTAssertTrue(cold.visiblePosts(scope).isEmpty,
                      "cached rows showed before cold-launch sync")
        XCTAssertTrue(cold.applyHostPage(full, scope: scope, connection: connection))
        XCTAssertEqual(cold.visiblePosts(scope).map(\.id), [kept.id],
                       "dismissed or deleted post resurrected on cold launch")
        XCTAssertEqual(cold.visiblePosts(scope).first?.reaction, .like,
                       "reaction lost on cold launch")
        XCTAssertEqual(try disk.load(owner).posts.map(\.id), [kept.id],
                       "deleted post survived in the cache")
        XCTAssertEqual(try disk.load(owner).hostSync?.localFeedback?["online"]?.dismissed,
                       true)

        // Once the host stops delivering it, the override is pruned
        // and the edition is unchanged.
        var settled = page(owner, editions: [batch], posts: [kept], from: 1, to: 1)
        settled.replacesProjection = true
        XCTAssertTrue(cold.applyHostPage(settled, scope: scope, connection: connection))
        XCTAssertEqual(cold.visiblePosts(scope).map(\.id), [kept.id])
        XCTAssertNil(try disk.load(owner).hostSync?.localFeedback)
    }

    /// Appear-then-vanish regression: an online-only post must survive
    /// verification/lease loss followed by a status-only re-sync (the
    /// host has nothing new, so it redelivers nothing), and repeated
    /// warm/cold cycles must yield the same posts in the same order.
    @MainActor
    func testTransientPostSurvivesVerificationLossAndStatusOnlyResync() async throws {
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil,
                                        profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        var batch = edition()
        let persisted = post("persisted", category: .news, edition: batch,
                             title: "Publisher post", body: "Offline-safe.")
        let online = post("online", category: .briefing, edition: batch,
                          title: "Online-only post", body: "Headline only.")
        batch.orderedPostIDs = [online.id, persisted.id]
        let first = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner,
                                 kind: .delta, baseWatermark: 0, watermark: 1,
                                 requestedCursor: nil, nextCursor: nil,
                                 editions: [batch], posts: [persisted],
                                 revokedSourceIDs: [], removedPostIDs: [], status: status,
                                 leaseSeconds: nil, transientEditions: [batch],
                                 transientPosts: [online])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let client = FeedCountingHostClient(response: first)
        let store = FeedStore(disk: disk, hostClient: client)
        store.activate(scope)
        XCTAssertTrue(store.applyHostPage(first, scope: scope, connection: connection))
        let expected = [online.id, persisted.id]
        XCTAssertEqual(store.visiblePosts(scope).map(\.id), expected)

        for cycle in 0..<3 {
            // Verification loss (lease expiry / transient failure with
            // no lease): rendering hides, state must not be destroyed.
            client.failure = .offline
            let failed = try XCTUnwrap(store.refreshHost(scope: scope, connection: connection))
            await failed.value
            XCTAssertTrue(store.visiblePosts(scope).isEmpty, "cycle \(cycle)")
            client.failure = nil
            // Status-only re-sync at the same watermark: the host
            // redelivers nothing. The online-only post must return.
            let statusOnly = page(owner, editions: [], posts: [], from: 1, to: 1)
            XCTAssertTrue(store.applyHostPage(statusOnly, scope: scope, connection: connection),
                          "cycle \(cycle)")
            XCTAssertEqual(store.visiblePosts(scope).map(\.id), expected,
                           "online-only post vanished after status-only re-sync, cycle \(cycle)")
        }

        // Same-scope reactivation (tab/scope churn) + status-only page.
        store.activate(scope)
        XCTAssertTrue(store.visiblePosts(scope).isEmpty)
        XCTAssertTrue(store.applyHostPage(page(owner, editions: [], posts: [], from: 1, to: 1),
                                           scope: scope, connection: connection))
        XCTAssertEqual(store.visiblePosts(scope).map(\.id), expected)

        // Cold launch: fresh store, authoritative full projection.
        var full = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner,
                                kind: .delta, baseWatermark: 1, watermark: 1,
                                requestedCursor: nil, nextCursor: nil,
                                editions: [batch], posts: [persisted],
                                revokedSourceIDs: [], removedPostIDs: [], status: status,
                                leaseSeconds: nil, transientEditions: [batch],
                                transientPosts: [online])
        full.replacesProjection = true
        let cold = FeedStore(disk: disk, hostClient: client)
        cold.activate(scope)
        XCTAssertTrue(cold.applyHostPage(full, scope: scope, connection: connection))
        XCTAssertEqual(cold.visiblePosts(scope).map(\.id), expected)
    }

    /// Invalid transient content fails the page atomically: the
    /// watermark must not advance past dropped content.
    @MainActor
    func testInvalidTransientContentFailsPageWithoutAdvancingWatermark() throws {
        let server = StoredHermesServer(address: "https://fixture.invalid", username: "fixture",
                                        password: "", installID: "fixture-a", version: nil,
                                        profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let batch = edition()
        let orphan = post("orphan", category: .briefing, edition: edition(.evening),
                          title: "Orphan", body: "Edition never delivered.")
        let bad = FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner,
                               kind: .delta, baseWatermark: 0, watermark: 1,
                               requestedCursor: nil, nextCursor: nil,
                               editions: [batch], posts: [],
                               revokedSourceIDs: [], removedPostIDs: [], status: status,
                               leaseSeconds: nil, transientEditions: [],
                               transientPosts: [orphan])
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = FeedDisk(directory: directory)
        let store = FeedStore(disk: disk, hostClient: FeedCountingHostClient(response: bad))
        store.activate(scope)
        XCTAssertFalse(store.applyHostPage(bad, scope: scope, connection: connection))
        XCTAssertNil(try disk.load(owner).hostSync,
                     "watermark advanced past dropped transient content")
    }

    #endif

    func testConversationContextAndSourceSelectionDoNotBlockHostProjection() throws {
        let owner = try owner()
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        let first = page(owner, editions: [batch], posts: [item])

        var contextOff = FeedSnapshot(owner: owner)
        contextOff.preferences.useConversationContext = false
        XCTAssertNoThrow(try FeedHostProjection.apply(first, to: &contextOff, receivedAt: now))

        var scoped = FeedSnapshot(owner: owner)
        scoped.preferences.selectedContextSessions = ["selected"]
        XCTAssertNoThrow(try FeedHostProjection.apply(first, to: &scoped, receivedAt: now))

        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(first, to: &snapshot, receivedAt: now)
        snapshot.removeHostProjection()
        XCTAssertTrue(snapshot.posts.isEmpty)
        XCTAssertTrue(snapshot.editions.isEmpty)
        XCTAssertNil(snapshot.hostSync)
        try snapshot.validate(for: owner)
    }

    func testWrongOwnerUnknownVersionAndStaleWatermarkAreAtomicFailures() throws {
        let owner = try owner()
        var snapshot = FeedSnapshot(owner: owner)
        let batch = edition()
        let item = post("a", category: .email, edition: batch, title: "Confirmation", body: "Room 4 is booked.")
        let first = page(owner, editions: [batch], posts: [item])
        try FeedHostProjection.apply(first, to: &snapshot, receivedAt: now)
        let original = snapshot
        for bad in [
            first,
            page(try self.owner("other"), editions: [], posts: [], from: 1, to: 2),
            page(owner, editions: [], posts: [], from: 1, to: 2, version: 99)
        ] {
            XCTAssertThrowsError(try FeedHostProjection.apply(bad, to: &snapshot, receivedAt: now))
            XCTAssertEqual(snapshot, original)
        }
    }

    func testDeltaPreservesHistoryFeedbackAndRevocationBlocksLateHistory() throws {
        let owner = try owner()
        let morning = edition()
        let evening = edition(.evening, date: now.addingTimeInterval(3600))
        let a = post("a", category: .email, edition: morning, title: "Confirmation", body: "Room 4 is booked.", sourceID: "mail-a")
        let b = post("b", category: .vault, edition: morning, title: "Notes", body: "A verified reference is saved.")
        let c = post("c", category: .project, edition: evening, title: "Review", body: "The review was approved.")
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [morning], posts: [a, b], next: "older"), to: &snapshot, receivedAt: now)
        snapshot.posts[1].reaction = .like
        try FeedHostProjection.apply(page(owner, editions: [evening], posts: [c], from: 1, to: 2, revoked: ["mail-a"]),
                                     to: &snapshot, receivedAt: now)
        XCTAssertEqual(Set(snapshot.posts.map(\.id)), [b.id, c.id])
        XCTAssertEqual(snapshot.posts.first(where: { $0.id == b.id })?.reaction, .like)
        try FeedHostProjection.apply(page(owner, editions: [morning], posts: [a], from: 2, to: 2,
                                           cursor: "older", kind: .history), to: &snapshot, receivedAt: now)
        XCTAssertEqual(Set(snapshot.posts.map(\.id)), [b.id, c.id])
        XCTAssertNil(snapshot.hostSync?.historyCursor)
        XCTAssertThrowsError(try FeedHostProjection.apply(page(owner, editions: [], posts: [], from: 2, to: 2,
                                                               cursor: "older", kind: .history), to: &snapshot, receivedAt: now))
    }

    func testHostOrderPreservedAndRepeatedSemanticUpdatesSuppressed() throws {
        let owner = try owner()
        var batch = edition()
        let a = post("a", category: .email, edition: batch, title: "First email", body: "The first event is confirmed.", score: 1)
        let b = post("b", category: .email, edition: batch, title: "Second email", body: "The second event is confirmed.", score: 0.95)
        let c = post("c", category: .calendar, edition: batch, title: "Calendar", body: "A review is scheduled.", score: 0.85)
        let d = post("d", category: .calendar, edition: batch, title: "Duplicate", body: "A review is scheduled.", score: 0.3, noveltyKey: "c")
        // Task 11.1/11.2: the host's ordered post IDs are authoritative, so
        // the phone preserves this order instead of re-scoring, and never
        // falls back to UUID ordering for posts sharing a timestamp.
        batch.orderedPostIDs = [a.id, b.id, c.id, d.id]
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [a, b, c, d]), to: &snapshot, receivedAt: now)
        XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).map(\.id), [a.id, b.id, c.id])
        snapshot.posts[2].dismissedAt = now
        XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).map(\.id), [a.id, b.id])
    }

    func testDuplicateOrderedIDsAndExpiredPostsDoNotTrapOrShow() throws {
        let owner = try owner()
        var batch = edition()
        let a = post("a", category: .email, edition: batch, title: "First", body: "One.")
        var b = post("b", category: .email, edition: batch, title: "Second", body: "Two.")
        b.hostDetails?.expiresAt = now.addingTimeInterval(-60)
        // A repeated id in the host order must not trap.
        batch.orderedPostIDs = [a.id, a.id, b.id]
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [a, b]),
                                     to: &snapshot, receivedAt: now)
        // Expired while the feed stays open: hidden at `now`, no resync.
        XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot, now: now).map(\.id), [a.id])
    }

    func testTransientSyncPageReplacesEditionOrderAndPostCopy() {
        var batch = edition()
        let a = post("a", category: .email, edition: batch, title: "First", body: "One.")
        let b = post("b", category: .email, edition: batch, title: "Second", body: "Two.")
        batch.orderedPostIDs = [a.id, b.id]
        var editions = [batch]
        var posts = [a, b]
        var revised = batch
        revised.orderedPostIDs = [b.id, a.id]
        var revisedA = a
        revisedA.hostDetails?.expiresAt = now.addingTimeInterval(3600)
        FeedHostProjection.mergeTransient(editions: [revised], posts: [revisedA],
                                          into: &editions, posts: &posts)
        XCTAssertEqual(editions.count, 1)
        XCTAssertEqual(editions[0].orderedPostIDs, [b.id, a.id])
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.first(where: { $0.id == a.id })?.hostDetails?.expiresAt,
                       now.addingTimeInterval(3600))
    }

    func testDurableRoundTripAndUnverifiedSourceAreRejected() throws {
        let owner = try owner()
        let batch = edition()
        let good = post("a", category: .calendar, edition: batch, title: "Review", body: "The calendar records a review.")
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [good]), to: &snapshot, receivedAt: now)
        let decoded = try JSONDecoder().decode(FeedSnapshot.self, from: JSONEncoder().encode(snapshot))
        try decoded.validate(for: owner)
        XCTAssertEqual(decoded, snapshot)
        var malformed = good
        malformed.sourceRevisions = []
        let original = snapshot
        XCTAssertThrowsError(try FeedHostProjection.apply(page(owner, editions: [], posts: [malformed], from: 1, to: 2),
                                                           to: &snapshot, receivedAt: now))
        XCTAssertEqual(snapshot, original)
    }
    // MARK: Feedback outbox (production sink state machine)

    private func intent(_ kind: FeedInteractionIntent.Kind, hostID: String = "post-a",
                        revision: String? = "rev-a") -> FeedInteractionIntent {
        FeedInteractionIntent(id: UUID(), postID: UUID(), hostID: hostID,
                              projectionRevision: 7, occurredAt: now, kind: kind,
                              artifactRevision: revision)
    }

    func testFeedbackOutboxEncodingAndClearRestoreSemantics() throws {
        var outbox = FeedFeedbackOutbox(binding: "fixture-binding")
        XCTAssertTrue(outbox.admit(intent(.feedback(reaction: .like, dismissed: false))))
        XCTAssertTrue(outbox.admit(intent(.feedback(reaction: nil, dismissed: false))))
        XCTAssertTrue(outbox.admit(intent(.feedback(reaction: nil, dismissed: true))))
        XCTAssertTrue(outbox.admit(intent(.feedback(reaction: nil, dismissed: false))))
        XCTAssertTrue(outbox.admit(intent(.discuss)))
        XCTAssertTrue(outbox.admit(intent(.discuss))) // deduped, no second event
        XCTAssertEqual(outbox.queue.map(\.action),
                       ["like", "clear_reaction", "dismiss", "restore", "discuss"])
        let scope = PersonalizationScope(installationID: "install-a", principalID: "principal-a",
                                         profileID: "profile-a", scopeID: "scope-a", epoch: 3)
        let body = try outbox.payload(for: outbox.queue[0], scope: scope)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["kind"] as? String, "feedback")
        let data = try XCTUnwrap(object["data"] as? [String: Any])
        XCTAssertEqual(Set(data.keys), ["event_id", "artifact_kind", "artifact_id", "revision",
                                        "occurred_at", "action", "previous_feedback_revision"])
        XCTAssertEqual(data["action"] as? String, "like")
        XCTAssertEqual(data["revision"] as? String, "rev-a")
        XCTAssertTrue(data["previous_feedback_revision"] is NSNull)
        XCTAssertEqual(data["occurred_at"] as? String, "2027-01-15T08:00:00.000Z")
        // Impressions and revision-less cached posts are never admitted.
        XCTAssertFalse(outbox.admit(intent(.impression(session: UUID(),
            minimumVisibleFraction: 1, visibleMilliseconds: 2000))))
        XCTAssertFalse(outbox.admit(intent(.feedback(reaction: .like, dismissed: false),
                                           hostID: "post-b", revision: nil)))
    }

    func testFeedbackOutboxCarriesIdeaAnswers() throws {
        var outbox = FeedFeedbackOutbox(binding: "fixture-binding")
        func idea(_ kind: FeedInteractionIntent.Kind) -> FeedInteractionIntent {
            FeedInteractionIntent(id: UUID(), postID: UUID(), hostID: "ip.a", projectionRevision: 0, occurredAt: now,
                                  kind: kind, artifactRevision: "rev-i", artifactKind: "idea_proposal")
        }
        XCTAssertTrue(outbox.admit(idea(.accept)))
        XCTAssertTrue(outbox.admit(idea(.accept))) // once is enough
        XCTAssertTrue(outbox.admit(idea(.feedback(reaction: nil, dismissed: true))))
        XCTAssertFalse(outbox.admit(intent(.accept)), "A post cannot be accepted.")
        XCTAssertEqual(outbox.queue.map(\.action), ["accept", "dismiss"])
        XCTAssertTrue(outbox.validates())
        let scope = PersonalizationScope(installationID: "install-a", principalID: "principal-a",
                                         profileID: "profile-a", scopeID: "scope-a", epoch: 3)
        let body = try outbox.payload(for: outbox.queue[0], scope: scope)
        let data = try XCTUnwrap((JSONSerialization.jsonObject(with: body) as? [String: Any])?["data"] as? [String: Any])
        XCTAssertEqual(data["artifact_kind"] as? String, "idea_proposal")
        // A queue saved by an older build has neither new field.
        let old = Data(#"{"binding":"b","queue":[{"eventID":"evt.a","artifactID":"post-a","artifactRevision":"r","action":"like","occurredAt":0,"attempts":0}],"desired":{"post-a":{"dismissed":false,"discussed":false}},"known":{}}"#.utf8)
        let restored = try JSONDecoder().decode(FeedFeedbackOutbox.self, from: old)
        XCTAssertTrue(restored.validates())
        XCTAssertTrue(String(decoding: try restored.payload(for: restored.queue[0], scope: scope), as: UTF8.self).contains("feed_post"))
    }

    func testFeedbackOutboxIdempotentReplayAndCASChaining() throws {
        var outbox = FeedFeedbackOutbox(binding: "fixture-binding")
        XCTAssertTrue(outbox.admit(intent(.feedback(reaction: .like, dismissed: false))))
        XCTAssertTrue(outbox.admit(intent(.feedback(reaction: .like, dismissed: true))))
        let scope = PersonalizationScope(installationID: "install-a", principalID: "principal-a",
                                         profileID: "profile-a", scopeID: "scope-a", epoch: 3)
        // Offline replay: persisted + reloaded queue re-sends byte-identical
        // payloads (same event_id), so the host ledger dedupes.
        let reloaded = try JSONDecoder().decode(
            FeedFeedbackOutbox.self, from: JSONEncoder().encode(outbox))
        XCTAssertEqual(reloaded, outbox)
        XCTAssertEqual(try reloaded.payload(for: reloaded.queue[0], scope: scope),
                       try outbox.payload(for: outbox.queue[0], scope: scope))
        // Ack chains the CAS base for the next event on the same artifact.
        let ack = PersonalizationAck(eventID: outbox.queue[0].eventID, applied: true,
                                     currentWatermark: 9, feedbackRevision: "fb-1")
        XCTAssertTrue(outbox.applyAck(ack))
        XCTAssertFalse(outbox.applyAck(ack)) // already dequeued
        let next = try outbox.payload(for: outbox.queue[0], scope: scope)
        let data = try XCTUnwrap((JSONSerialization.jsonObject(with: next)
            as? [String: Any])?["data"] as? [String: Any])
        XCTAssertEqual(data["previous_feedback_revision"] as? String, "fb-1")
        XCTAssertEqual(data["action"] as? String, "dismiss")
    }

    func testFeedbackOutboxScopeIsolationEpochFenceAndBounds() {
        var outbox = FeedFeedbackOutbox(binding: "binding-a")
        XCTAssertTrue(outbox.admit(intent(.feedback(reaction: .like, dismissed: false))))
        outbox.fence(epoch: 3)
        XCTAssertEqual(outbox.queue.count, 1)
        outbox.fence(epoch: 4) // authorization changed: never replay under it
        XCTAssertTrue(outbox.queue.isEmpty)
        XCTAssertTrue(outbox.desired.isEmpty)
        // A queue persisted under another binding fails validation for use
        // here: the coordinator only loads the file for its own binding
        // and re-checks outbox.binding before admitting or sending.
        var other = FeedFeedbackOutbox(binding: "binding-b")
        XCTAssertTrue(other.admit(intent(.discuss)))
        XCTAssertNotEqual(other.binding, outbox.binding)
        XCTAssertTrue(other.validates())
        var full = FeedFeedbackOutbox(binding: "binding-a")
        for index in 0..<FeedFeedbackOutbox.maxQueued {
            XCTAssertTrue(full.admit(intent(.feedback(reaction: .like, dismissed: false),
                                            hostID: "post-\(index)")))
        }
        XCTAssertFalse(full.admit(intent(.feedback(reaction: .like, dismissed: false),
                                         hostID: "post-overflow")))
        XCTAssertEqual(full.queue.count, FeedFeedbackOutbox.maxQueued)
    }

    /// A full projection at the same watermark deletes cached posts
    /// and editions the host no longer delivers (superseded/deleted),
    /// instead of the additive merge keeping them forever.
    func testFullProjectionReconcilesCacheAfterDeletion() throws {
        let owner = try owner()
        let oldBatch = edition(.morning, date: now.addingTimeInterval(-86400))
        let newBatch = edition(.evening, date: now)
        let stale = post("stale", category: .news, edition: oldBatch,
                         title: "Superseded post", body: "From the old edition.")
        let current = post("current", category: .news, edition: newBatch,
                           title: "Current post", body: "From the new edition.")
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(
            page(owner, editions: [oldBatch, newBatch], posts: [stale, current]),
            to: &snapshot, receivedAt: now)
        XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).count, 2)
        var full = page(owner, editions: [newBatch], posts: [current], from: 1, to: 1)
        full.replacesProjection = true
        try FeedHostProjection.apply(full, to: &snapshot, receivedAt: now)
        XCTAssertEqual(snapshot.posts.map(\.id), [current.id],
                       "superseded post survived cache reconciliation")
        XCTAssertEqual(snapshot.editions.map(\.id), [newBatch.id],
                       "superseded edition survived cache reconciliation")
        XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).map(\.id), [current.id])
        XCTAssertEqual(snapshot.hostSync?.watermark, 1)
    }

    func testRepairedInstructionsCollapseDuplicatedAbout() {
        XCTAssertEqual(
            FeedPreferences.repairedInstructions(
                "Make me a feed about  about my interests. Keep the tone clear."),
            "Make me a feed about my interests. Keep the tone clear.")
        XCTAssertEqual(
            FeedPreferences.repairedInstructions(FeedPreferences.defaultInstructions),
            FeedPreferences.defaultInstructions)
        XCTAssertEqual(
            FeedPreferences.repairedInstructions("Trains and Utrecht cycling."),
            "Trains and Utrecht cycling.")
    }

    /// A post joining an existing edition revises the edition's host
    /// order; the delta carrying that revision must apply (it used to
    /// fail the whole page on every retry, hiding the edition).
    func testDeltaRevisingEditionOrderAppliesJoinedPost() throws {
        let owner = try owner()
        var batch = edition()
        let first = post("first", category: .news, edition: batch,
                         title: "First", body: "Already in the edition.")
        batch.orderedPostIDs = [first.id]
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [first]),
                                     to: &snapshot, receivedAt: now)
        let joined = post("joined", category: .briefing, edition: batch,
                          title: "Joined", body: "Added to the same edition later.")
        var revised = batch
        revised.orderedPostIDs = [joined.id, first.id]
        try FeedHostProjection.apply(
            page(owner, editions: [revised], posts: [joined], from: 1, to: 2),
            to: &snapshot, receivedAt: now)
        XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).map(\.id),
                       [joined.id, first.id])
        XCTAssertEqual(snapshot.hostSync?.watermark, 2)
    }

    /// Same-revision host content revisions upsert; local feedback wins.
    func testSameRevisionPostRevisionUpsertsAndKeepsLocalFeedback() throws {
        let owner = try owner()
        let batch = edition()
        let item = post("a", category: .news, edition: batch,
                        title: "Original", body: "First copy.")
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [item]),
                                     to: &snapshot, receivedAt: now)
        snapshot.posts[0].reaction = .like
        let revised = FeedPost(id: item.id, editionID: item.editionID,
                               headline: "Revised headline", body: item.body,
                               postedAt: item.postedAt, category: item.category,
                               sources: item.sources, why: item.why,
                               sourceRevisions: item.sourceRevisions,
                               hostDetails: item.hostDetails)
        try FeedHostProjection.apply(
            page(owner, editions: [batch], posts: [revised], from: 1, to: 2),
            to: &snapshot, receivedAt: now)
        XCTAssertEqual(snapshot.posts.first?.headline, "Revised headline")
        XCTAssertEqual(snapshot.posts.first?.reaction, .like)
    }

    /// A stale snapshot/delta arriving after a newer delta is rejected
    /// whole; an empty advancing delta never erases live posts.
    func testStalePageAfterDeltaRejectedAndEmptyDeltaKeepsLivePosts() throws {
        let owner = try owner()
        let batch = edition()
        let item = post("a", category: .news, edition: batch,
                        title: "Live", body: "Must stay.")
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [item]),
                                     to: &snapshot, receivedAt: now)
        try FeedHostProjection.apply(page(owner, editions: [], posts: [], from: 1, to: 2),
                                     to: &snapshot, receivedAt: now)
        XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).map(\.id), [item.id],
                       "empty delta erased a live post")
        let settled = snapshot
        var staleFull = page(owner, editions: [], posts: [], from: 1, to: 1)
        staleFull.replacesProjection = true
        XCTAssertThrowsError(try FeedHostProjection.apply(staleFull, to: &snapshot,
                                                          receivedAt: now))
        XCTAssertEqual(snapshot, settled, "stale full projection overwrote newer state")
    }

    /// Repeated full/delta cycles over the same authoritative state
    /// yield identical posts in identical order (no flicker).
    func testRepeatedProjectionCyclesAreStable() throws {
        let owner = try owner()
        var batch = edition()
        let a = post("a", category: .news, edition: batch, title: "A", body: "One.")
        let b = post("b", category: .email, edition: batch, title: "B", body: "Two.")
        batch.orderedPostIDs = [b.id, a.id]
        var snapshot = FeedSnapshot(owner: owner)
        try FeedHostProjection.apply(page(owner, editions: [batch], posts: [a, b]),
                                     to: &snapshot, receivedAt: now)
        let expected = FeedHostProjection.visiblePosts(snapshot).map(\.id)
        XCTAssertEqual(expected, [b.id, a.id])
        for cycle in 0..<3 {
            var full = page(owner, editions: [batch], posts: [a, b], from: 1, to: 1)
            full.replacesProjection = true
            try FeedHostProjection.apply(full, to: &snapshot, receivedAt: now)
            XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).map(\.id), expected,
                           "cycle \(cycle)")
            try FeedHostProjection.apply(page(owner, editions: [], posts: [], from: 1, to: 1),
                                         to: &snapshot, receivedAt: now)
            XCTAssertEqual(FeedHostProjection.visiblePosts(snapshot).map(\.id), expected,
                           "status-only cycle \(cycle)")
        }
    }

}


#if DEBUG
@MainActor
private final class FeedRecordingInteractionSink: FeedInteractionSink {
    private(set) var events: [FeedInteractionIntent] = []
    func admit(_ intent: FeedInteractionIntent, scope: CocoSettingsScope,
               connection: HermesConnection) -> Bool {
        events.append(intent)
        return true
    }
}

@MainActor
private final class FeedCountingHostClient: FeedHostClient {
    let response: FeedHostPage
    let delayed: Bool
    private(set) var calls = 0
    var failure: FeedHostClientError?
    private var continuation: CheckedContinuation<FeedHostPage, Error>?

    init(response: FeedHostPage, delayed: Bool = false) {
        self.response = response
        self.delayed = delayed
    }

    func page(for request: FeedHostRequest, scope: CocoSettingsScope,
              connection: HermesConnection) async throws -> FeedHostPage {
        calls += 1
        if let failure { throw failure }
        if !delayed { return response }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func complete() {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: response)
    }
}
#endif

/// Publisher article blocks: wire decoding, provenance wiring and the
/// source check. Synthetic data only.
@MainActor
final class FeedPublisherArticleTests: XCTestCase {
    private let destination = "https://example.com/fixture-article"

    private func wirePost(blocks: String, sources: String) throws -> PersonalizationPost {
        let json = """
        {"id":"fp.fixture1","revision":"r1","edition_id":"ed.fixture1",
         "category":"news","title":"Fixture article headline",
         "body":"A fictional summary of the article.",
         "why":"From Example Publisher, a selected source.",
         "semantic_key":"fs.fixture1","sources":\(sources),
         "preview_ids":[],"created_at":"2027-01-15T12:00:00.000Z",
         "expires_at":null,"relevance":0.8,"urgency":0.4,"usefulness":0.7,
         "offline_display_allowed":true,"artwork":"technology",
         "blocks":\(blocks)}
        """
        return try PersonalizationPost(PersonalizationJSONParser.parse(Data(json.utf8)))
    }

    private func sourceJSON(_ id: String) -> String {
        """
        {"source_id":"\(id)","record_id":"rec.\(id)","revision":"rev1",
         "grant_id":"grant1","grant_revision":"grev1"}
        """
    }

    private var articleBlock: String {
        """
        [{"kind":"publisher_article","title":"Example Publisher",
          "subtitle":"2027-01-15","destination":"\(destination)"}]
        """
    }

    func testPublisherArticleDecodesWithDestination() throws {
        let post = try wirePost(blocks: articleBlock,
                                sources: "[\(sourceJSON("web1"))]")
        XCTAssertEqual(post.blocks.count, 1)
        XCTAssertEqual(post.blocks.first?.kind, "publisher_article")
        XCTAssertEqual(post.blocks.first?.destination, destination)
        XCTAssertEqual(post.blocks.first?.destinationURL?.absoluteString, destination)
        XCTAssertTrue(post.blocks.first?.valid == true)
    }

    func testPublisherArticleWithoutBoundedHTTPSDestinationIsSkipped() throws {
        for blocks in [
            #"[{"kind":"publisher_article","title":"Example Publisher"}]"#,
            #"[{"kind":"publisher_article","title":"Example Publisher","destination":"http://example.com/a"}]"#,
            #"[{"kind":"publisher_article","title":"Example Publisher","destination":"https://example.com/a#fragment"}]"#,
        ] {
            let post = try wirePost(blocks: blocks, sources: "[\(sourceJSON("web1"))]")
            XCTAssertTrue(post.blocks.isEmpty, blocks)
        }
    }

    func testDestinationOnOtherKindsIsDroppedAndUnknownKindsSkipped() throws {
        let post = try wirePost(
            blocks: """
            [{"kind":"job","title":"Coordinator","destination":"\(destination)"},
             {"kind":"future_kind","title":"Later"}]
            """,
            sources: "[\(sourceJSON("web1"))]")
        XCTAssertEqual(post.blocks.map(\.kind), ["job"])
        XCTAssertNil(post.blocks.first?.destination)
        XCTAssertTrue(post.blocks.first?.valid == true)
    }

    func testFeedPostAttachesDestinationToItsSingleSource() throws {
        let wire = try wirePost(blocks: articleBlock,
                                sources: "[\(sourceJSON("web1"))]")
        let edition = FeedEdition(id: UUID(), slot: .morning, timeZoneID: "UTC",
                                  createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                  mode: .host, modelIdentifier: nil,
                                  idempotencyKey: "fixture-edition")
        let scope = PersonalizationScope(installationID: "fixture",
                                         principalID: "fixture",
                                         profileID: "default",
                                         scopeID: "fixture-scope", epoch: 1)
        let post = PersonalizationSyncCoordinator.feedPost(
            wire, sequence: 1, edition: edition, scope: scope, categories: [:])
        let details = try XCTUnwrap(post.hostDetails)
        XCTAssertEqual(details.sources.count, 1)
        XCTAssertEqual(details.sources.first?.title, "Example Publisher")
        XCTAssertEqual(details.sources.first?.url, destination)
        XCTAssertTrue(details.allows(try XCTUnwrap(URL(string: destination))))
        XCTAssertEqual(details.blocks?.first?.kind, "publisher_article")
        XCTAssertTrue(details.validates(post))
    }

    func testFeedPostDropsArticleBlockWhenAttributionWouldBeAGuess() throws {
        let wire = try wirePost(
            blocks: articleBlock,
            sources: "[\(sourceJSON("web1")),\(sourceJSON("notes1"))]")
        let edition = FeedEdition(id: UUID(), slot: .morning, timeZoneID: "UTC",
                                  createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                  mode: .host, modelIdentifier: nil,
                                  idempotencyKey: "fixture-edition")
        let scope = PersonalizationScope(installationID: "fixture",
                                         principalID: "fixture",
                                         profileID: "default",
                                         scopeID: "fixture-scope", epoch: 1)
        let post = PersonalizationSyncCoordinator.feedPost(
            wire, sequence: 1, edition: edition, scope: scope, categories: [:])
        let details = try XCTUnwrap(post.hostDetails)
        XCTAssertNil(details.blocks)
        XCTAssertTrue(details.sources.allSatisfy { $0.url == nil })
        XCTAssertTrue(details.validates(post))
    }

    func testNonNewsBlocksDecodeWithDestinationAndSource() throws {
        // Host Task 5.5 kinds must survive the wire allowlist with
        // their destination and source_id, not be skipped as unknown.
        for kind in ["opportunity", "official_notice", "release",
                     "event", "programme", "forecast"] {
            let blocks = """
            [{"kind":"\(kind)","title":"Example Careers",
              "subtitle":"2027-01-15","destination":"\(destination)",
              "source_id":"web1"}]
            """
            let post = try wirePost(blocks: blocks,
                                    sources: "[\(sourceJSON("web1"))]")
            XCTAssertEqual(post.blocks.count, 1, kind)
            XCTAssertEqual(post.blocks.first?.kind, kind, kind)
            XCTAssertEqual(post.blocks.first?.destination, destination, kind)
            XCTAssertEqual(post.blocks.first?.sourceID, "web1", kind)
            XCTAssertNil(post.blocks.first?.imageURL, kind)
            XCTAssertTrue(post.blocks.first?.valid == true, kind)
        }
        // Without a bounded HTTPS destination a non-news block
        // degrades like a publisher article: skipped, post survives.
        for blocks in [
            #"[{"kind":"opportunity","title":"Example Careers"}]"#,
            #"[{"kind":"opportunity","title":"Example Careers","destination":"http://example.com/a"}]"#,
        ] {
            let post = try wirePost(blocks: blocks,
                                    sources: "[\(sourceJSON("web1"))]")
            XCTAssertTrue(post.blocks.isEmpty, blocks)
        }
        // A hero image on a non-news block is dropped, never carried:
        // only publisher articles have a reviewed image CDN.
        let imaged = try wirePost(
            blocks: """
            [{"kind":"opportunity","title":"Example Careers",
              "destination":"\(destination)","source_id":"web1",
              "imageURL":"https://www.swift.org/assets/hero.png"}]
            """,
            sources: "[\(sourceJSON("web1"))]")
        XCTAssertEqual(imaged.blocks.count, 1)
        XCTAssertNil(imaged.blocks.first?.imageURL)
        XCTAssertTrue(imaged.blocks.first?.valid == true)
    }

    func testFeedPostAttachesNonNewsDestinationToNamedSource() throws {
        // Contract: block.source_id names a wire sources[].source_id.
        // In a multi-source post the opportunity destination attaches
        // to exactly that source and the block is kept.
        let blocks = """
        [{"kind":"opportunity","title":"Example Careers",
          "subtitle":"2027-01-15","destination":"\(destination)",
          "source_id":"web1"}]
        """
        let wire = try wirePost(
            blocks: blocks,
            sources: "[\(sourceJSON("web1")),\(sourceJSON("notes1"))]")
        let edition = FeedEdition(id: UUID(), slot: .morning, timeZoneID: "UTC",
                                  createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                  mode: .host, modelIdentifier: nil,
                                  idempotencyKey: "fixture-edition")
        let scope = PersonalizationScope(installationID: "fixture",
                                         principalID: "fixture",
                                         profileID: "default",
                                         scopeID: "fixture-scope", epoch: 1)
        let post = PersonalizationSyncCoordinator.feedPost(
            wire, sequence: 1, edition: edition, scope: scope, categories: [:])
        let details = try XCTUnwrap(post.hostDetails)
        XCTAssertEqual(details.blocks?.first?.kind, "opportunity")
        XCTAssertEqual(details.sources.first { $0.id == "web1" }?.url, destination)
        XCTAssertNil(details.sources.first { $0.id == "notes1" }?.url)
        XCTAssertTrue(details.validates(post))
    }

    func testFeedPostDropsBlockNamingRecordIDInsteadOfSourceID() throws {
        // A source_id that names a record (rec.web1) rather than a
        // wire source matches nothing: the destination is dropped
        // rather than misattributed, even though a legacy block with
        // no source_id at all would keep the single-source rule.
        let blocks = """
        [{"kind":"opportunity","title":"Example Careers",
          "destination":"\(destination)","source_id":"rec.web1"}]
        """
        let wire = try wirePost(blocks: blocks,
                                sources: "[\(sourceJSON("web1"))]")
        let edition = FeedEdition(id: UUID(), slot: .morning, timeZoneID: "UTC",
                                  createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                                  mode: .host, modelIdentifier: nil,
                                  idempotencyKey: "fixture-edition")
        let scope = PersonalizationScope(installationID: "fixture",
                                         principalID: "fixture",
                                         profileID: "default",
                                         scopeID: "fixture-scope", epoch: 1)
        let post = PersonalizationSyncCoordinator.feedPost(
            wire, sequence: 1, edition: edition, scope: scope, categories: [:])
        let details = try XCTUnwrap(post.hostDetails)
        XCTAssertNil(details.blocks)
        XCTAssertTrue(details.sources.allSatisfy { $0.url == nil })
        XCTAssertTrue(details.validates(post))
    }

    func testBlockValidityBoundsDestination() {
        XCTAssertFalse(FeedBlock(kind: "publisher_article",
                                 title: "Example Publisher").valid)
        XCTAssertFalse(FeedBlock(kind: "job", title: "Coordinator",
                                 destination: destination).valid)
        let long = "https://example.com/" + String(repeating: "a", count: 520)
        XCTAssertFalse(FeedBlock(kind: "publisher_article",
                                 title: "Example Publisher",
                                 destination: long).valid)
        XCTAssertTrue(FeedBlock(kind: "publisher_article",
                                title: "Example Publisher",
                                destination: destination).valid)
    }

    func testValidationRejectsDestinationOutsidePostSources() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let source = FeedHostSource(id: "source-1", category: "news",
                                    revision: "fixture-r1", title: "Authorized source",
                                    observedAt: now, excerpt: nil, url: nil)
        let details = FeedHostDetails(
            hostID: "fixture-post", revision: 1, origin: .generated,
            category: .news, noveltyKey: "fixture-novelty", relevance: 0.8,
            urgency: 0.4, sources: [source], attachments: [],
            blocks: [FeedBlock(kind: "publisher_article",
                               title: "Example Publisher",
                               destination: destination)])
        let post = FeedPost(id: UUID(), editionID: UUID(),
                            headline: "Fixture article headline",
                            body: "A fictional summary.", postedAt: now,
                            category: .update, sources: [source.reference],
                            why: "From Example Publisher.",
                            sourceRevisions: [FeedEvidenceRevision(
                                source: source.reference, revision: source.revision)],
                            hostDetails: details)
        XCTAssertFalse(details.validates(post))
    }

    func testCachedBlockWithoutDestinationStillDecodes() throws {
        let block = try JSONDecoder().decode(
            FeedBlock.self,
            from: Data(#"{"kind":"job","title":"Coordinator"}"#.utf8))
        XCTAssertNil(block.destination)
        XCTAssertTrue(block.valid)
    }

    private let heroImage =
        "https://cdn.mos.cms.futurecdn.net/V6SvrcSrgkGPXjNbAgMyNf-750-80.jpg.webp"

    private func articleBlock(imageJSON: String) -> String {
        """
        [{"kind":"publisher_article","title":"Example Publisher",
          "subtitle":"2027-01-15","destination":"\(destination)",
          "imageURL":\(imageJSON)}]
        """
    }

    func testPublisherArticleDecodesWithAllowlistedHeroImage() throws {
        for image in [heroImage,
                      "https://developer.apple.com/assets/elements/icons/swift/swift-96x96_2x.png",
                      "https://www.home-assistant.io/images/blog/hero.jpg?width=750",
                      "https://www.swift.org/assets/hero.PNG",
                      "https://devimages-cdn.apple.com/hero.avif",
                      "https://www.musicradar.com/hero.jpeg"] {
            let post = try wirePost(blocks: articleBlock(imageJSON: "\"\(image)\""),
                                    sources: "[\(sourceJSON("web1"))]")
            XCTAssertEqual(post.blocks.first?.imageURL, image, image)
            XCTAssertEqual(post.blocks.first?.thumbnailURL?.absoluteString, image, image)
            XCTAssertTrue(post.blocks.first?.valid == true, image)
        }
    }

    func testPublisherArticleWithoutHeroImageStillDecodes() throws {
        // Older hosts and older cached posts carry no imageURL at all.
        let post = try wirePost(blocks: articleBlock,
                                sources: "[\(sourceJSON("web1"))]")
        XCTAssertEqual(post.blocks.count, 1)
        XCTAssertNil(post.blocks.first?.imageURL)
        XCTAssertNil(post.blocks.first?.thumbnailURL)
        XCTAssertTrue(post.blocks.first?.valid == true)
    }

    func testInvalidHeroImageDegradesToNilAndPostSurvives() throws {
        let oversized = "https://developer.apple.com/" +
            String(repeating: "a", count: 1024) + ".png"
        let invalid = [
            "\"http://cdn.mos.cms.futurecdn.net/hero.jpg\"",
            "\"https://example.com/hero.jpg\"",
            "\"https://cdn.mos.cms.futurecdn.net.evil.example/hero.jpg\"",
            "\"https://developer.apple.com/hero.svg\"",
            "\"https://developer.apple.com/hero\"",
            "\"https://developer.apple.com/hero.png#fragment\"",
            "\"https://developer.apple.com:8443/hero.png\"",
            "\"https://user@developer.apple.com/hero.png\"",
            "\"https://developer.apple.com/her o.png\"",
            "\"\(oversized)\"",
            "\"\"",
            "123",
            "true",
            "[\"https://developer.apple.com/hero.png\"]",
        ]
        for imageJSON in invalid {
            let post = try wirePost(blocks: articleBlock(imageJSON: imageJSON),
                                    sources: "[\(sourceJSON("web1"))]")
            XCTAssertEqual(post.blocks.count, 1, imageJSON)
            XCTAssertNil(post.blocks.first?.imageURL, imageJSON)
            XCTAssertNil(post.blocks.first?.thumbnailURL, imageJSON)
            XCTAssertEqual(post.blocks.first?.destination, destination, imageJSON)
            XCTAssertTrue(post.blocks.first?.valid == true, imageJSON)
        }
    }

    func testHeroImageOnOtherKindsIsDropped() throws {
        let post = try wirePost(
            blocks: """
            [{"kind":"job","title":"Coordinator","imageURL":"\(heroImage)"}]
            """,
            sources: "[\(sourceJSON("web1"))]")
        XCTAssertEqual(post.blocks.map(\.kind), ["job"])
        XCTAssertNil(post.blocks.first?.imageURL)
        XCTAssertTrue(post.blocks.first?.valid == true)
    }

    func testBlockValidityBoundsHeroImage() {
        XCTAssertTrue(FeedBlock(kind: "publisher_article",
                                title: "Example Publisher",
                                destination: destination,
                                imageURL: heroImage).valid)
        XCTAssertFalse(FeedBlock(kind: "publisher_article",
                                 title: "Example Publisher",
                                 destination: destination,
                                 imageURL: "https://example.com/hero.jpg").valid)
        XCTAssertFalse(FeedBlock(kind: "job", title: "Coordinator",
                                 imageURL: heroImage).valid)
        // The image joins the block identity: a new hero is a new row
        // content, not a silent in-place swap.
        XCTAssertNotEqual(
            FeedBlock(kind: "publisher_article", title: "Example Publisher",
                      destination: destination).id,
            FeedBlock(kind: "publisher_article", title: "Example Publisher",
                      destination: destination, imageURL: heroImage).id)
    }

    func testCachedBlockImageRoundTripsAndInvalidCachedImageDecodesToNil() throws {
        let block = FeedBlock(kind: "publisher_article",
                              title: "Example Publisher",
                              destination: destination, imageURL: heroImage)
        let decoded = try JSONDecoder().decode(
            FeedBlock.self, from: JSONEncoder().encode(block))
        XCTAssertEqual(decoded, block)

        let stale = try JSONDecoder().decode(
            FeedBlock.self,
            from: Data("""
            {"kind":"publisher_article","title":"Example Publisher",
             "destination":"\(destination)",
             "imageURL":"https://example.com/hero.jpg"}
            """.utf8))
        XCTAssertNil(stale.imageURL)
        XCTAssertTrue(stale.valid)

        let older = try JSONDecoder().decode(
            FeedBlock.self,
            from: Data("""
            {"kind":"publisher_article","title":"Example Publisher",
             "destination":"\(destination)"}
            """.utf8))
        XCTAssertNil(older.imageURL)
        XCTAssertTrue(older.valid)
    }

    func testThumbnailRequestCarriesNoCookiesOrReferrer() throws {
        let request = FeedThumbnailLoader().request(for: try XCTUnwrap(URL(string: heroImage)))
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.value(forHTTPHeaderField: "Referer"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testThumbnailCacheReusesMemoryButNotAfterOfflineRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let legacy = root.appendingPathComponent("FeedThumbnails", isDirectory: true)
        let unrelated = root.appendingPathComponent("unrelated-cache")
        let manager = FileManager.default
        try manager.createDirectory(at: legacy, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try Data([1]).write(to: legacy.appendingPathComponent("old-response"))
        try Data([2]).write(to: unrelated)

        let url = try XCTUnwrap(URL(string: heroImage))
        let loader = FeedThumbnailLoader(legacyCacheRoot: root, protocolClasses: [OnlineHeroProtocol.self])
        XCTAssertFalse(manager.fileExists(atPath: legacy.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([2]))
        XCTAssertNil(loader.cachedImage(for: url))
        let fetched = await loader.image(for: url)
        let image = try XCTUnwrap(fetched)
        let reused = await loader.image(for: url)
        XCTAssertTrue(reused === image)

        let relaunched = FeedThumbnailLoader(legacyCacheRoot: root, protocolClasses: [OfflineHeroProtocol.self])
        XCTAssertNil(relaunched.cachedImage(for: url))
        let offline = await relaunched.image(for: url)
        XCTAssertNil(offline)
        XCTAssertFalse(manager.fileExists(atPath: legacy.path))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), ["unrelated-cache"])

        loader.clear(imageURLs: [url])
        XCTAssertNil(loader.cachedImage(for: url))
    }

    private class OfflineHeroProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }

    private final class OnlineHeroProtocol: OfflineHeroProtocol, @unchecked Sendable {
        override func startLoading() {
            guard let url = request.url, let image = UIImage(systemName: "photo")?.pngData(),
                  let reply = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "image/png", "Cache-Control": "public, max-age=3600"]) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData))
                return
            }
            client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .allowed)
            client?.urlProtocol(self, didLoad: image)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    func testAutomaticRefreshThrottleOnlyWithVisiblePostsAndFreshSync() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func throttled(force: Bool = false, older: Bool = false,
                       verified: Bool = true, visible: Bool = true,
                       phase: FeedHostStatus.Phase? = .ready,
                       syncedAgo: TimeInterval? = 60) -> Bool {
            FeedStore.shouldThrottleAutomaticHostRefresh(
                force: force, older: older, verified: verified,
                hasVisiblePosts: visible, phase: phase,
                lastSyncedAt: syncedAgo.map { now.addingTimeInterval(-$0) },
                now: now)
        }
        XCTAssertTrue(throttled())
        XCTAssertTrue(throttled(syncedAgo: 299))
        XCTAssertFalse(throttled(syncedAgo: 300))
        XCTAssertFalse(throttled(syncedAgo: 3600))
        XCTAssertFalse(throttled(force: true))          // pull-to-refresh / manual
        XCTAssertFalse(throttled(older: true))          // load earlier posts
        XCTAssertFalse(throttled(verified: false))      // first load after launch
        XCTAssertFalse(throttled(visible: false))       // empty feed
        XCTAssertFalse(throttled(phase: .generating))   // edition completing
        XCTAssertFalse(throttled(syncedAgo: nil))       // never synced
        XCTAssertFalse(throttled(syncedAgo: -60))       // clock skew: resync
    }

    func testSettingsParseWithAndWithoutFeedInstructions() throws {
        func settings(_ extra: [String: PersonalizationJSON]) throws -> PersonalizationSettings {
            var object: [String: PersonalizationJSON] = [
                "id": .string("settings"), "revision": .string("v1"),
                "enabled": .bool(true), "feed_enabled": .bool(true),
                "ideas_enabled": .bool(true), "excluded_categories": .array([]),
            ]
            for (key, value) in extra { object[key] = value }
            return try PersonalizationSettings(.object(object))
        }
        // Hosts predating the field: absent means nil, everything else same.
        XCTAssertNil(try settings([:]).feedInstructions)
        let saved = try settings(["feed_instructions": .string("Trains and Utrecht cycling.")])
        XCTAssertEqual(saved.feedInstructions, "Trains and Utrecht cycling.")
        XCTAssertThrowsError(try settings(["feed_instructions": .string("   ")]))
        XCTAssertThrowsError(try settings(["feed_instructions": .string(
            String(repeating: "x", count: 4001))]))
        XCTAssertThrowsError(try settings(["unknown": .bool(true)]))
    }

    func testArtworkVocabularyResolvesToDrawnObjects() {
        for id in FeedArtwork.known {
            let canonical = FeedArtwork.canonical(id)
            XCTAssertTrue(FeedArtwork.known.contains(canonical), id)
            XCTAssertEqual(FeedArtwork.canonical(canonical), canonical, id)
        }
        XCTAssertEqual(FeedArtwork.canonical("article"), "newspaper")
        XCTAssertEqual(FeedArtwork.canonical("job"), "briefcase")
        XCTAssertEqual(FeedArtwork.canonical("not-a-subject"), "general")
    }
}
