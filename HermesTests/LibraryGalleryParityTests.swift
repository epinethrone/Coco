import XCTest
import UIKit
@testable import Hermes

final class LibraryGalleryParityTests: XCTestCase {
    private let scope = LibraryArtifactScope(address: "https://host.example", username: "owner",
                                             installID: "install-1", profile: "default")!

    private func artifact(_ session: String, _ message: Int, _ path: String,
                          title: String = "Chat", time: Double? = nil) -> LibraryArtifact {
        LibraryArtifact(sessionID: session, messageID: "row-\(message)", sessionTitle: title, path: path,
                        name: (path as NSString).lastPathComponent,
                        timestamp: time.map(Date.init(timeIntervalSince1970:)))
    }

    private func session(_ id: String, _ title: String = "Chat", active: Double = 1_000) -> FeedContextSession {
        FeedContextSession(id: id, title: title, lastActive: Date(timeIntervalSince1970: active))
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-parity-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: Historical retrieval beyond the old window

    func testIndexRetainsArtifactsBeyondOldSessionAndArtifactWindow() {
        var index = LibraryArtifactIndexSnapshot(scope: scope)
        for s in 0..<30 {
            let found = (0..<5).map { artifact("chat\(s)", $0, "/work/s\(s)/file\($0).png", time: Double(s * 10 + $0)) }
            index.ingest(session: session("chat\(s)", active: Double(s)), artifacts: found, messageWindowLimited: false)
        }
        XCTAssertEqual(index.count, 150)
        XCTAssertGreaterThan(index.count, LibraryArtifactPolicy.maxArtifacts)
        XCTAssertEqual(index.coverage.sessionsScanned, 30)
        // The oldest session (outside the former six-session window) is still searchable.
        let oldest = index.query(LibraryArtifactQuery(text: "", filter: .all, sessionID: "chat0", offset: 0, limit: 50))
        XCTAssertEqual(oldest.items.count, 5)
    }

    @MainActor func testRecordsAcceptsLargerMessageWindowButKeepsDefaultBound() throws {
        let rows: [[String: Any]] = (1...120).map { i in
            ["role": "assistant", "row_id": i, "timestamp": Double(i), "content": i == 1 ? "MEDIA: /work/old.pdf" : "ok"]
        }
        let data = try JSONSerialization.data(withJSONObject: ["session_id": "chat1", "profile": "default", "messages": rows])
        let chat = session("chat1")
        XCTAssertThrowsError(try LibraryArtifactPolicy.records(data, session: chat, profile: "default"))
        let found = try LibraryArtifactPolicy.records(data, session: chat, profile: "default",
                                                      messageLimit: LibraryArtifactDiscovery.messagePageLimit)
        XCTAssertEqual(found.map(\.path), ["/work/old.pdf"])
    }

    func testCatalogPageHasNoFreshnessWindowAndRejectsForeignProfiles() throws {
        let old = Date().addingTimeInterval(-400 * 24 * 3600).timeIntervalSince1970
        let rows: [[String: Any]] = [
            ["id": "old1", "title": "Archive work", "profile": "default", "source": "cli", "archived": false,
             "hidden": false, "last_active": old],
            ["id": "auto", "title": "Worker", "profile": "default", "source": "cron", "archived": false,
             "hidden": false, "last_active": old]
        ]
        let page = try LibraryArtifactDiscovery.catalogPage(
            JSONSerialization.data(withJSONObject: ["sessions": rows, "total": 57]), profile: "default")
        XCTAssertEqual(page.sessions.map(\.id), ["old1"])
        XCTAssertEqual(page.returned, 2)
        XCTAssertEqual(page.total, 57)
        var foreign = rows
        foreign[0]["profile"] = "other"
        XCTAssertThrowsError(try LibraryArtifactDiscovery.catalogPage(
            JSONSerialization.data(withJSONObject: ["sessions": foreign]), profile: "default"))
        XCTAssertThrowsError(try LibraryArtifactDiscovery.catalogPage(
            JSONSerialization.data(withJSONObject: ["sessions": [], "storage": ["error": "busy"]]), profile: "default"))
    }

    func testExactSessionAcceptsOldHistoryButNotArchivedOrUnknownHidden() throws {
        let old = Date().addingTimeInterval(-200 * 24 * 3600).timeIntervalSince1970
        func row(_ extra: [String: Any]) throws -> Data {
            var base: [String: Any] = ["id": "s1", "profile": "default", "source": "desktop", "archived": false,
                                       "hidden": false, "last_active": old, "title": "Plans"]
            base.merge(extra) { $1 }
            return try JSONSerialization.data(withJSONObject: base)
        }
        XCTAssertEqual(try LibraryArtifactDiscovery.exactSession(row([:]), key: "s1", profile: "default")?.title, "Plans")
        XCTAssertNil(try LibraryArtifactDiscovery.exactSession(row(["archived": true]), key: "s1", profile: "default"))
        XCTAssertNil(try LibraryArtifactDiscovery.exactSession(row(["hidden": true]), key: "s1", profile: "default"))
        XCTAssertEqual(try LibraryArtifactDiscovery.exactSession(row(["hidden": true, "title": "Bot Chat"]),
                                                                 key: "s1", profile: "default")?.title, "Main chat")
        XCTAssertThrowsError(try LibraryArtifactDiscovery.exactSession(row(["profile": "other"]), key: "s1", profile: "default"))
    }

    // MARK: Coverage

    func testCoverageReportsPartialUntilEverySessionIsRead() {
        var index = LibraryArtifactIndexSnapshot(scope: scope)
        XCTAssertEqual(index.coverage.truncatedReason, .notStarted)
        XCTAssertFalse(index.coverage.isComplete)

        index.ingest(session: session("a"), artifacts: [artifact("a", 1, "/w/a.pdf")], messageWindowLimited: false)
        index.recordCatalogPage(offset: 0, returned: 20, limit: 20, total: 45)
        XCTAssertEqual(index.coverage.truncatedReason, .moreSessions)
        XCTAssertEqual(index.coverage.totalKnownSessions, 45)
        XCTAssertTrue(index.coverage.summary.contains("of 45"))

        index.recordCatalogPage(offset: 20, returned: 20, limit: 20, total: 45)
        XCTAssertFalse(index.coverage.isComplete)
        index.recordCatalogPage(offset: 40, returned: 5, limit: 20, total: 45)
        XCTAssertEqual(index.cursor.nextOffset, 45)
        XCTAssertTrue(index.coverage.isComplete)

        index.recordFailure(sessionID: "b")
        XCTAssertEqual(index.coverage.truncatedReason, .sessionFailures)
        XCTAssertEqual(index.coverage.failedSessions, 1)
        index.ingest(session: session("b"), artifacts: [], messageWindowLimited: true)
        XCTAssertEqual(index.coverage.truncatedReason, .messageWindow)
        index.ingest(session: session("b"), artifacts: [], messageWindowLimited: false)
        XCTAssertNil(index.coverage.truncatedReason)
    }

    func testCoverageWithoutHostTotalEndsOnShortPage() {
        var index = LibraryArtifactIndexSnapshot(scope: scope)
        index.recordCatalogPage(offset: 0, returned: 20, limit: 20, total: nil)
        XCTAssertNil(index.coverage.totalKnownSessions)
        XCTAssertFalse(index.cursor.reachedEnd)
        index.recordCatalogPage(offset: 20, returned: 3, limit: 20, total: nil)
        XCTAssertTrue(index.cursor.reachedEnd)
        XCTAssertEqual(index.coverage.totalKnownSessions, 23)
    }

    func testMessageWindowLimitedReadsHostPagination() {
        XCTAssertTrue(LibraryArtifactDiscovery.messageWindowLimited(Data(#"{"pagination":{"has_more":true}}"#.utf8)))
        XCTAssertFalse(LibraryArtifactDiscovery.messageWindowLimited(Data(#"{"pagination":{"has_more":false}}"#.utf8)))
        XCTAssertFalse(LibraryArtifactDiscovery.messageWindowLimited(Data(#"{"messages":[]}"#.utf8)))
    }

    // MARK: Search, filters, pagination

    func testSearchAndFilterCombinations() {
        var index = LibraryArtifactIndexSnapshot(scope: scope)
        index.ingest(session: session("trip", "Trip planning"), artifacts: [
            artifact("trip", 1, "/w/beach.png", title: "Trip planning", time: 5),
            artifact("trip", 2, "/w/itinerary.pdf", title: "Trip planning", time: 4),
            artifact("trip", 3, "/w/clip.mov", title: "Trip planning", time: 3)
        ], messageWindowLimited: false)
        index.ingest(session: session("code", "Refactor"), artifacts: [
            artifact("code", 1, "/w/main.swift", title: "Refactor", time: 2),
            artifact("code", 2, "/w/voice.m4a", title: "Refactor", time: 1),
            artifact("code", 3, "/w/data.json", title: "Refactor", time: 0)
        ], messageWindowLimited: false)
        func names(_ text: String, _ filter: LibraryMediaFilter) -> [String] {
            index.query(LibraryArtifactQuery(text: text, filter: filter, offset: 0, limit: 50)).items.map(\.name)
        }
        XCTAssertEqual(names("", .all).count, 6)
        XCTAssertEqual(names("", .images), ["beach.png"])
        XCTAssertEqual(names("", .video), ["clip.mov"])
        XCTAssertEqual(names("", .audio), ["voice.m4a"])
        XCTAssertEqual(names("", .documents), ["itinerary.pdf"])
        XCTAssertEqual(names("", .code), ["main.swift", "data.json"])
        XCTAssertEqual(names("trip", .all), ["beach.png", "itinerary.pdf", "clip.mov"])
        XCTAssertEqual(names("trip", .video), ["clip.mov"])
        XCTAssertEqual(names("application/json", .all), ["data.json"])
        XCTAssertEqual(names("refactor audio", .all), ["voice.m4a"])
        XCTAssertEqual(names("code", .code), ["main.swift", "data.json"])
        XCTAssertEqual(names("nothing-here", .all), [])
    }

    func testPaginationIsStableAndDeduplicated() {
        var index = LibraryArtifactIndexSnapshot(scope: scope)
        let found = (0..<50).map { artifact("big", $0, "/w/\($0).png", time: Double($0)) }
        index.ingest(session: session("big"), artifacts: found + [artifact("big", 99, "/w/./7.png", time: 1)],
                     messageWindowLimited: false)
        XCTAssertEqual(index.count, 50)
        var seen: [String] = []
        var offset: Int? = 0
        while let next = offset {
            let page = index.query(LibraryArtifactQuery(text: "", filter: .all, offset: next, limit: 24))
            XCTAssertEqual(page.totalMatches, 50)
            seen += page.items.map(\.id.rawValue)
            offset = page.nextOffset
        }
        XCTAssertEqual(seen.count, 50)
        XCTAssertEqual(Set(seen).count, 50)
        XCTAssertEqual(index.query(LibraryArtifactQuery(text: "", filter: .all, offset: 0, limit: 1)).items.first?.name, "49.png")
        // The later delivery of the same normalized path wins inside a session.
        let seven = index.artifact(ArtifactIdentifier(scope: scope, sessionID: "big", path: "/w/7.png"))
        XCTAssertEqual(seven?.messageID, "row-7")
    }

    func testReingestReplacesSessionRowsAndRemoveDropsThem() {
        var index = LibraryArtifactIndexSnapshot(scope: scope)
        index.ingest(session: session("s", active: 1), artifacts: [artifact("s", 1, "/w/a.pdf"), artifact("s", 2, "/w/b.pdf")],
                     messageWindowLimited: false)
        XCTAssertFalse(index.needsScan(session("s", active: 1)))
        XCTAssertTrue(index.needsScan(session("s", active: 2)))
        index.ingest(session: session("s", active: 2), artifacts: [artifact("s", 3, "/w/c.pdf")], messageWindowLimited: false)
        XCTAssertEqual(index.query(LibraryArtifactQuery()).items.map(\.name), ["c.pdf"])
        index.remove(sessionID: "s")
        XCTAssertEqual(index.count, 0)
        XCTAssertTrue(index.needsScan(session("s", active: 2)))
        // Rows from another session are refused.
        index.ingest(session: session("s"), artifacts: [artifact("other", 1, "/w/x.pdf")], messageWindowLimited: false)
        XCTAssertEqual(index.count, 0)
    }

    // MARK: Stable identity and scope isolation

    func testArtifactIdentifierIsStableScopedAndRoundTrips() throws {
        let one = ArtifactIdentifier(scope: scope, sessionID: "chat1", path: "/work//out/./report.pdf")
        let two = ArtifactIdentifier(scope: scope, sessionID: "chat1", path: "/work/out/report.pdf")
        XCTAssertEqual(one, two)
        XCTAssertEqual(one.artifactKey, "/work/out/report.pdf")
        XCTAssertEqual(one.legacyID, "chat1:/work/out/report.pdf")
        XCTAssertEqual(ArtifactIdentifier(rawValue: one.rawValue), one)
        XCTAssertTrue(one.rawValue.hasPrefix(scope.digest + "|chat1|"))
        XCTAssertFalse(one.rawValue.contains("host.example"))
        XCTAssertNil(ArtifactIdentifier(rawValue: "only|two"))
        XCTAssertNil(ArtifactIdentifier(rawValue: "x|bad id|/a"))
        XCTAssertNil(ArtifactIdentifier(rawValue: "x|chat|/a//b"))
        XCTAssertNotEqual(ArtifactIdentifier(scope: scope, sessionID: "chat2", path: "/work/out/report.pdf"), one)
        XCTAssertEqual(ArtifactIdentifier.normalizedIdentity("./a/./b"), "./a/b")
        XCTAssertEqual(ArtifactIdentifier.normalizedIdentity("~/x//y"), "~/x/y")
        XCTAssertEqual(try JSONDecoder().decode(ArtifactIdentifier.self, from: JSONEncoder().encode(one)), one)
    }

    func testScopeKeysAreCollisionFreeAndFailClosedWithoutInstallation() {
        let other = LibraryArtifactScope(address: "https://host.example", username: "owner",
                                         installID: "install-1", profile: "work")!
        let reinstalled = LibraryArtifactScope(address: "https://host.example", username: "owner",
                                               installID: "install-2", profile: "default")!
        let tricky1 = LibraryArtifactScope(address: "a", username: "bc", installID: "d", profile: "p")!
        let tricky2 = LibraryArtifactScope(address: "ab", username: "c", installID: "d", profile: "p")!
        XCTAssertNotEqual(scope.digest, other.digest)
        XCTAssertNotEqual(scope.digest, reinstalled.digest)
        XCTAssertNotEqual(tricky1.ownerKey, tricky2.ownerKey)
        XCTAssertNil(LibraryArtifactScope(address: "https://host.example", username: "owner", installID: nil, profile: "default"))
        XCTAssertNil(LibraryArtifactScope(address: "https://host.example", username: "owner", installID: "  ", profile: "default"))
        let a = LibraryArtifactScope(ephemeralAddress: "https://host.example", username: "owner", profile: "default")
        let b = LibraryArtifactScope(ephemeralAddress: "https://host.example", username: "owner", profile: "default")
        XCTAssertFalse(a.isDurable)
        XCTAssertNotEqual(a.digest, b.digest)
        XCTAssertNotEqual(ArtifactIdentifier(scope: scope, sessionID: "c", path: "/a.png"),
                          ArtifactIdentifier(scope: other, sessionID: "c", path: "/a.png"))
    }

    func testDurableStoreIsolatesProfilesAndSkipsEphemeralScopes() throws {
        let store = LibraryArtifactIndexStore(directory: try temporaryDirectory())
        var index = LibraryArtifactIndexSnapshot(scope: scope)
        index.ingest(session: session("chat1"), artifacts: [artifact("chat1", 1, "/w/a.png", time: 1)], messageWindowLimited: true)
        index.recordCatalogPage(offset: 0, returned: 20, limit: 20, total: 90)
        try store.save(index)
        let loaded = try XCTUnwrap(store.load(scope))
        XCTAssertEqual(loaded, index)
        XCTAssertEqual(loaded.coverage, index.coverage)

        let other = LibraryArtifactScope(address: scope.address, username: scope.username,
                                         installID: scope.installID, profile: "work")!
        XCTAssertNil(store.load(other))

        let file = store.directory.appendingPathComponent(scope.digest + ".json")
        let values = try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, .complete)
        }

        let ephemeral = LibraryArtifactScope(ephemeralAddress: scope.address, username: "owner", profile: "default")
        try store.save(LibraryArtifactIndexSnapshot(scope: ephemeral))
        XCTAssertNil(store.load(ephemeral))

        try Data("corrupt".utf8).write(to: file)
        XCTAssertNil(store.load(scope))
        store.remove(scope)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Media kinds

    func testMediaKindClassificationAndIndexableExtensions() {
        XCTAssertEqual(LibraryMediaKind.classify("a.PNG"), .image)
        XCTAssertEqual(LibraryMediaKind.classify("a.mp4"), .video)
        XCTAssertEqual(LibraryMediaKind.classify("a.mov"), .video)
        XCTAssertEqual(LibraryMediaKind.classify("a.m4v"), .video)
        XCTAssertEqual(LibraryMediaKind.classify("a.mp3"), .audio)
        XCTAssertEqual(LibraryMediaKind.classify("a.m4a"), .audio)
        XCTAssertEqual(LibraryMediaKind.classify("a.wav"), .audio)
        XCTAssertEqual(LibraryMediaKind.classify("a.swift"), .code)
        XCTAssertEqual(LibraryMediaKind.classify("a.py"), .code)
        XCTAssertEqual(LibraryMediaKind.classify("a.json"), .code)
        XCTAssertEqual(LibraryMediaKind.classify("page.html"), .code)
        XCTAssertEqual(LibraryMediaKind.classify("a.pdf"), .document)
        XCTAssertEqual(LibraryMediaKind.classify("a.zip"), .other)
        XCTAssertEqual(LibraryMediaKind.mimeType(for: "a.mov"), "video/quicktime")
        XCTAssertEqual(LibraryMediaKind.mimeType(for: "a.mp3"), "audio/mpeg")
        XCTAssertTrue(LibraryMediaKind.isIndexable("a.zip"))
        XCTAssertFalse(LibraryMediaKind.isIndexable("a.exe"))
        XCTAssertFalse(LibraryMediaKind.isIndexable(".env"))
        XCTAssertTrue(LibraryMediaFilter.documents.matches(.other))
        XCTAssertFalse(LibraryMediaFilter.images.matches(.video))
        let text = "MEDIA: /w/clip.m4v\nMEDIA: /w/tool.py\nMEDIA: /w/run.exe\nMEDIA: /w/../x.py"
        XCTAssertEqual(LibraryArtifactPolicy.deliveredPaths(text), ["/w/clip.m4v", "/w/tool.py"])
    }

    // MARK: Media cache

    private actor Counter {
        var value = 0
        func next() -> Int { value += 1; return value }
    }

    func testCacheHitsAvoidDuplicateLoadsAndDiskSurvivesMemoryPurge() async throws {
        let cache = LibraryMediaCache(directory: try temporaryDirectory())
        let key = LibraryMediaCacheKey(scope: "s1", artifact: "a", variant: .thumbnail)
        let counter = Counter()
        let load: @Sendable () async throws -> LibraryMediaFetch = {
            _ = await counter.next()
            return .bytes(Data("bytes".utf8), LibraryMediaValidator(etag: "1", size: 5))
        }
        let first = try await cache.data(for: key, load: load)
        let second = try await cache.data(for: key, load: load)
        XCTAssertEqual(first, second)
        var loads = await counter.value
        XCTAssertEqual(loads, 1)
        await cache.purgeMemory()
        let third = try await cache.data(for: key, load: load)
        XCTAssertEqual(third, first)
        loads = await counter.value
        XCTAssertEqual(loads, 1)
        let stats = await cache.statistics()
        XCTAssertEqual(stats.diskEntries, 1)
        XCTAssertEqual(stats.memoryEntries, 1)
    }

    func testConcurrentRequestsShareOneInFlightLoad() async throws {
        let cache = LibraryMediaCache(directory: nil)
        let key = LibraryMediaCacheKey(scope: "s", artifact: "a", variant: .original)
        let counter = Counter()
        let load: @Sendable () async throws -> LibraryMediaFetch = {
            _ = await counter.next()
            try await Task.sleep(nanoseconds: 200_000_000)
            return .bytes(Data([1, 2, 3]), nil)
        }
        async let a = cache.data(for: key, load: load)
        async let b = cache.data(for: key, load: load)
        async let c = cache.data(for: key, load: load)
        let results = try await [a, b, c]
        XCTAssertEqual(Set(results), [Data([1, 2, 3])])
        let loads = await counter.value
        XCTAssertEqual(loads, 1)
        let inFlight = await cache.statistics().inFlight
        XCTAssertEqual(inFlight, 0)
    }

    func testLRUEvictsLeastRecentlyUsedEntry() async throws {
        let cache = LibraryMediaCache(directory: nil, memoryLimit: 1_000, memoryCountLimit: 2)
        func key(_ name: String) -> LibraryMediaCacheKey { LibraryMediaCacheKey(scope: "s", artifact: name, variant: .thumbnail) }
        let counter = Counter()
        let load: @Sendable () async throws -> LibraryMediaFetch = {
            _ = await counter.next()
            return .bytes(Data(repeating: 1, count: 100), nil)
        }
        _ = try await cache.data(for: key("a"), load: load)
        _ = try await cache.data(for: key("b"), load: load)
        _ = try await cache.data(for: key("a"), load: load) // touch a
        _ = try await cache.data(for: key("c"), load: load) // evicts b
        let cachedA = await cache.cached(key("a"))
        let cachedB = await cache.cached(key("b"))
        XCTAssertNotNil(cachedA)
        XCTAssertNil(cachedB)
        let loads = await counter.value
        XCTAssertEqual(loads, 3)
        // Entries above half the memory budget are never admitted.
        let big = LibraryMediaCacheKey(scope: "s", artifact: "big", variant: .original)
        _ = try await cache.data(for: big) { .bytes(Data(repeating: 0, count: 600), nil) }
        let cachedBig = await cache.cached(big)
        XCTAssertNil(cachedBig)
    }

    func testChangedValidatorAndMissingFileDropStaleBytes() async throws {
        let cache = LibraryMediaCache(directory: try temporaryDirectory())
        let key = LibraryMediaCacheKey(scope: "s", artifact: "doc", variant: .original)
        _ = try await cache.data(for: key, expected: LibraryMediaValidator(etag: "v1", size: 3)) {
            .bytes(Data("old".utf8), LibraryMediaValidator(etag: "v1", size: 3))
        }
        let same = await cache.cached(key, expected: LibraryMediaValidator(etag: "v1", size: nil))
        XCTAssertEqual(same, Data("old".utf8))
        let changed = try await cache.data(for: key, expected: LibraryMediaValidator(etag: "v2", size: 3)) {
            .bytes(Data("new".utf8), LibraryMediaValidator(etag: "v2", size: 3))
        }
        XCTAssertEqual(changed, Data("new".utf8))
        await cache.purgeMemory()
        let afterChange = await cache.cached(key, expected: LibraryMediaValidator(etag: "v1", size: nil))
        XCTAssertNil(afterChange)

        let missingKey = LibraryMediaCacheKey(scope: "s", artifact: "gone", variant: .original)
        _ = try await cache.data(for: missingKey) { .bytes(Data("x".utf8), LibraryMediaValidator(etag: "1", size: 1)) }
        await cache.purgeMemory()
        // A forced reload (moved/deleted file) reports missing and evicts.
        do {
            _ = try await cache.data(for: missingKey, expected: LibraryMediaValidator(etag: "moved", size: nil)) { .missing }
            XCTFail("missing must throw")
        } catch {
            XCTAssertEqual(error as? LibraryMediaCacheError, .missing)
        }
        let afterMissing = await cache.cached(missingKey)
        XCTAssertNil(afterMissing)
    }

    func testFailedLoadIsRetriedAndOversizedRejected() async throws {
        let cache = LibraryMediaCache(directory: nil, maxEntryBytes: 4)
        let key = LibraryMediaCacheKey(scope: "s", artifact: "a", variant: .original)
        let counter = Counter()
        do {
            _ = try await cache.data(for: key) { _ = await counter.next(); throw LibraryReadError.failed }
            XCTFail("expected failure")
        } catch {}
        let value = try await cache.data(for: key) { _ = await counter.next(); return .bytes(Data([1]), nil) }
        XCTAssertEqual(value, Data([1]))
        let loads = await counter.value
        XCTAssertEqual(loads, 2)
        let large = LibraryMediaCacheKey(scope: "s", artifact: "large", variant: .original)
        do {
            _ = try await cache.data(for: large) { .bytes(Data(repeating: 0, count: 10), nil) }
            XCTFail("expected tooLarge")
        } catch {
            XCTAssertEqual(error as? LibraryMediaCacheError, .tooLarge)
        }
    }

    func testCancellingTheOnlyWaiterCancelsTheLoad() async throws {
        let cache = LibraryMediaCache(directory: nil)
        let key = LibraryMediaCacheKey(scope: "s", artifact: "slow", variant: .original)
        let started = expectation(description: "load started")
        let cancelled = expectation(description: "load cancelled")
        let task = Task {
            try await cache.data(for: key) {
                started.fulfill()
                do {
                    try await Task.sleep(nanoseconds: 10_000_000_000)
                } catch {
                    cancelled.fulfill()
                    throw error
                }
                return .bytes(Data([9]), nil)
            }
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        await fulfillment(of: [cancelled], timeout: 5)
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let cached = await cache.cached(key)
        XCTAssertNil(cached)
    }

    func testScopeInvalidationFencesLateResultsAndIsolatesOtherProfiles() async throws {
        let cache = LibraryMediaCache(directory: try temporaryDirectory())
        let old = LibraryMediaCacheKey(scope: "profileA", artifact: "a", variant: .thumbnail)
        let kept = LibraryMediaCacheKey(scope: "profileB", artifact: "a", variant: .thumbnail)
        _ = try await cache.data(for: kept) { .bytes(Data("B".utf8), nil) }
        let started = expectation(description: "started")
        let pending = Task {
            try await cache.data(for: old) {
                started.fulfill()
                try? await Task.sleep(nanoseconds: 300_000_000)
                return .bytes(Data("A".utf8), nil)
            }
        }
        await fulfillment(of: [started], timeout: 5)
        await cache.invalidate(scope: "profileA", removingDisk: true)
        do {
            _ = try await pending.value
            XCTFail("a result from an invalidated scope must not be published")
        } catch {}
        let staleA = await cache.cached(old)
        XCTAssertNil(staleA)
        let keptB = await cache.cached(kept)
        XCTAssertEqual(keptB, Data("B".utf8))
        // Same artifact name in another scope never crosses over.
        XCTAssertNotEqual(old.fileStem, kept.fileStem)
    }

    func testValidatorParsesHostStat() throws {
        let value = try LibraryMediaValidator.stat(Data(#"{"path":"/w/a","size":12,"stamp":"123-12","mtimeMs":5}"#.utf8))
        XCTAssertEqual(value, LibraryMediaValidator(etag: "123-12", size: 12))
        XCTAssertThrowsError(try LibraryMediaValidator.stat(Data(#"{"error":"ENOENT"}"#.utf8)))
        XCTAssertTrue(LibraryMediaValidator(etag: nil, size: 3).agrees(with: LibraryMediaValidator(etag: "x", size: 3)))
        XCTAssertFalse(LibraryMediaValidator(etag: "a", size: 3).agrees(with: LibraryMediaValidator(etag: "b", size: 3)))
        XCTAssertFalse(LibraryMediaValidator(etag: nil, size: 3).agrees(with: LibraryMediaValidator(etag: nil, size: 4)))
    }

    // MARK: Players and previews

    func testAudioFormattingAndRates() {
        XCTAssertEqual(LibraryAudioFormat.time(0), "0:00")
        XCTAssertEqual(LibraryAudioFormat.time(65.9), "1:05")
        XCTAssertEqual(LibraryAudioFormat.time(3_725), "1:02:05")
        XCTAssertEqual(LibraryAudioFormat.time(.nan), "0:00")
        XCTAssertEqual(LibraryAudioFormat.time(-3), "0:00")
        XCTAssertEqual(LibraryAudioFormat.rateLabel(1), "1×")
        XCTAssertEqual(LibraryAudioFormat.rateLabel(1.5), "1.5×")
        XCTAssertTrue(LibraryAudioFormat.rates.contains(1))
    }

    func testCodeHighlighterTokenizesWithoutLosingText() {
        let source = "let x = \"hi\" // note\nfunc go() { return 42 }"
        let tokens = LibraryCodeHighlighter.tokens(source, language: .swift)
        XCTAssertEqual(tokens.map { String($0.1) }.joined(), source)
        XCTAssertTrue(tokens.contains { $0.0 == .keyword && $0.1 == "let" })
        XCTAssertTrue(tokens.contains { $0.0 == .string && $0.1 == "\"hi\"" })
        XCTAssertTrue(tokens.contains { $0.0 == .comment && $0.1 == "// note" })
        XCTAssertTrue(tokens.contains { $0.0 == .number && $0.1 == "42" })
        XCTAssertEqual(LibraryCodeHighlighter.language(for: "a.py"), .python)
        XCTAssertNil(LibraryCodeHighlighter.language(for: "a.txt"))
        let long = String(repeating: "a", count: LibraryCodeHighlighter.highlightLimit + 10)
        XCTAssertEqual(String(LibraryCodeHighlighter.highlight(long, language: .swift).characters).count, long.count)
    }

    func testStructuredPreviewPrettyJSONAndCSVRecords() {
        XCTAssertEqual(LibraryStructuredPreview.prettyJSON(#"{"b":1,"a":[1,2]}"#),
                       "{\n  \"a\" : [\n    1,\n    2\n  ],\n  \"b\" : 1\n}")
        XCTAssertNil(LibraryStructuredPreview.prettyJSON("not json"))
        let records = LibraryStructuredPreview.csvRecords("name,note\n\"Smith, J\",\"said \"\"hi\"\"\"\nLee,\n")
        XCTAssertEqual(records?.count, 2)
        XCTAssertEqual(records?.first?.fields.map(\.label), ["name", "note"])
        XCTAssertEqual(records?.first?.fields.map(\.value), ["Smith, J", "said \"hi\""])
        XCTAssertEqual(records?.last?.fields.map(\.value), ["Lee", ""])
        XCTAssertNil(LibraryStructuredPreview.csvRecords("single column\nvalue"))
    }

    func testStreamTicketParsingRejectsUnsafeValuesAndURLsCarryNoCredentials() throws {
        XCTAssertEqual(try LibraryStreamTicket.parse(Data(#"{"ticket":"abc_123-XYZ"}"#.utf8)), "abc_123-XYZ")
        XCTAssertThrowsError(try LibraryStreamTicket.parse(Data(#"{"ticket":""}"#.utf8)))
        XCTAssertThrowsError(try LibraryStreamTicket.parse(Data(#"{"ticket":"a&token=b"}"#.utf8)))
        let base = try XCTUnwrap(URL(string: "https://host.example"))
        let url = try XCTUnwrap(LibraryStreamTicket.url(base: base, path: "/w/clip.mp4", ticket: "t1", profile: "default"))
        XCTAssertEqual(url.path, "/api/files/stream")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(Set(items.map(\.name)), ["path", "profile", "ticket"])
        XCTAssertNil(LibraryStreamTicket.url(base: try XCTUnwrap(URL(string: "https://user:pw@host.example")),
                                             path: "/a", ticket: "t", profile: "default"))
    }

    func testPosterFrameGeneratesFromLocalVideo() async throws {
        let url = try temporaryDirectory().appendingPathComponent("clip.mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await LibraryVideoFixture.write(to: url)
        let data = try await LibraryPosterFrame.generate(from: url, maxDimension: 64)
        let image = try XCTUnwrap(UIImage(data: data))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), 64)
    }
}

import AVFoundation

/// Writes a tiny synthetic H.264 clip for poster-frame tests.
private enum LibraryVideoFixture {
    static func write(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? LibraryReadError.failed }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            guard let pool = adaptor.pixelBufferPool else { throw LibraryReadError.failed }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw LibraryReadError.failed }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, Int32(frame * 8), CVPixelBufferGetDataSize(buffer))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? LibraryReadError.failed }
    }
}
