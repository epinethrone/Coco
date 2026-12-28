import XCTest
@testable import Hermes

final class IdeaStorageTests: XCTestCase {
    private func server(address: String = "https://one.example", username: String = "alice",
                        installID: String? = "install-a", profile: String = "default") -> StoredHermesServer {
        StoredHermesServer(address: address, username: username, password: "fixture",
                           installID: installID, version: nil, profile: profile)
    }

    private func disk() -> IdeaDisk {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return IdeaDisk(directory: directory)
    }

    func testCatalogStableUniqueAndExplicitlyCurated() throws {
        XCTAssertFalse(Idea.catalog.isEmpty)
        XCTAssertEqual(Set(Idea.catalog.map(\.id)).count, Idea.catalog.count)
        XCTAssertTrue(Idea.catalog.allSatisfy {
            Idea.sectionOrder.contains($0.category) && !$0.title.isEmpty &&
            !$0.excerpt.isEmpty && !$0.prompt.isEmpty && !$0.includedName.isEmpty
        })
        XCTAssertNil(Idea.find("missing"))
    }

    func testDismissalAndRestoreSurviveReload() throws {
        let storage = disk()
        let owner = try XCTUnwrap(FeedOwner(server()))
        let id = try XCTUnwrap(Idea.catalog.first?.id)
        var snapshot = try storage.load(owner)
        XCTAssertEqual(snapshot.visible, Idea.catalog)
        snapshot.dismissed.insert(id)
        try storage.save(snapshot, for: owner)
        var restored = try storage.load(owner)
        XCTAssertFalse(restored.visible.contains { $0.id == id })
        restored.dismissed.remove(id)
        try storage.save(restored, for: owner)
        XCTAssertEqual(try storage.load(owner).visible, Idea.catalog)
    }

    func testOwnerIsolationAndServerRemoval() throws {
        let storage = disk()
        let owner = try XCTUnwrap(FeedOwner(server()))
        let profile = try XCTUnwrap(FeedOwner(server(profile: "second")))
        let account = try XCTUnwrap(FeedOwner(server(username: "bob")))
        let install = try XCTUnwrap(FeedOwner(server(installID: "install-b")))
        let otherServer = try XCTUnwrap(FeedOwner(server(address: "https://two.example")))
        let id = try XCTUnwrap(Idea.catalog.first?.id)
        for target in [owner, profile, account, install, otherServer] {
            XCTAssertTrue(try storage.load(target).dismissed.isEmpty)
            try storage.save(IdeaSnapshot(owner: target, dismissed: [id]), for: target)
        }
        try storage.removeServer(owner.account.address)
        try storage.removeServer(owner.account.address)
        for target in [owner, profile, account, install] {
            XCTAssertTrue(try storage.load(target).dismissed.isEmpty)
        }
        XCTAssertEqual(try storage.load(otherServer).dismissed, [id])
    }

    func testRejectsWrongOwnerUnsupportedVersionAndCorruption() throws {
        let storage = disk()
        let owner = try XCTUnwrap(FeedOwner(server()))
        let other = try XCTUnwrap(FeedOwner(server(profile: "second")))
        XCTAssertThrowsError(try storage.save(IdeaSnapshot(owner: other), for: owner))
        XCTAssertThrowsError(try storage.save(IdeaSnapshot(version: 2, owner: owner), for: owner))
        XCTAssertThrowsError(try storage.save(IdeaSnapshot(owner: owner, dismissed: ["../bad"]), for: owner))
        try storage.save(IdeaSnapshot(owner: owner), for: owner)
        let corrupt = Data("invalid json".utf8)
        try corrupt.write(to: storage.file(for: owner), options: .atomic)
        XCTAssertThrowsError(try storage.load(owner))
        XCTAssertEqual(try Data(contentsOf: storage.file(for: owner)), corrupt)
        XCTAssertNil(FeedOwner(server(installID: nil)))
    }

    func testProfileLifecycleBlocksFeedbackAndAllowsRestoredProfile() throws {
        let storage = disk()
        let record = server()
        let other = try XCTUnwrap(FeedOwner(server(profile: "second")))
        let id = try XCTUnwrap(Idea.catalog.first?.id)
        XCTAssertNil(storage.profileLifecycleBlocker(server: record, profile: "second"))
        try storage.save(IdeaSnapshot(owner: other, dismissed: [id]), for: other)
        XCTAssertNotNil(storage.profileLifecycleBlocker(server: record, profile: "second"))
        XCTAssertNil(storage.profileLifecycleBlocker(server: record, profile: "third"))
        try storage.save(IdeaSnapshot(owner: other), for: other)
        XCTAssertNil(storage.profileLifecycleBlocker(server: record, profile: "second"))
        try Data("invalid".utf8).write(to: storage.file(for: other), options: .atomic)
        XCTAssertNotNil(storage.profileLifecycleBlocker(server: record, profile: "second"))
    }

    func testPersonalSuggestionsRequireTwoDistinctSelectedMessages() throws {
        func evidence(_ session: String, _ id: String, _ terms: [String]) -> FeedContextEvidence {
            FeedContextEvidence(source: FeedSource(kind: .conversation, recordID: session, messageID: id),
                                timestamp: .now, revision: "revision-" + id, terms: terms)
        }
        let first = evidence("first", "one", ["music", "project"])
        let second = evidence("first", "two", ["song"])
        let unselected = evidence("other", "three", ["project", "music"])
        let repeated = FeedContextIndex.build([first, first, unselected])
        XCTAssertTrue(IdeaContextPlan.candidates(repeated, selected: ["first"]).isEmpty)
        let index = FeedContextIndex.build([first, second, unselected])
        let candidates = IdeaContextPlan.candidates(index, selected: ["first"])
        XCTAssertEqual(candidates.map { $0.idea.id }, ["context-creative-v1"])
        XCTAssertEqual(candidates.first?.sessionIDs, ["first"])
        XCTAssertEqual(candidates.first?.revisions.count, 2)
        XCTAssertFalse(try XCTUnwrap(candidates.first).idea.prompt.contains("revision-"))
        XCTAssertTrue(IdeaContextPlan.candidates(index, selected: []).isEmpty)
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertTrue(candidate.isSupported(by: index, selected: ["first"]))
        XCTAssertFalse(candidate.isSupported(by: index, selected: ["other"]))
        XCTAssertFalse(candidate.isSupported(by: FeedContextIndex.build([first]), selected: ["first"]))
        let edited = FeedContextEvidence(source: second.source, timestamp: second.timestamp,
                                         revision: "edited", terms: second.terms)
        XCTAssertFalse(candidate.isSupported(by: FeedContextIndex.build([first, edited]), selected: ["first"]))
    }

    @MainActor
    func testTranscriptProducesIdeasUsingBoundedVocabulary() throws {
        let now = Date()
        let stamp = now.timeIntervalSince1970 - 60
        let rows: [[String: Any]] = [
            ["role": "user", "row_id": 1, "timestamp": stamp,
             "content": "The music and songs need a creative direction."],
            ["role": "user", "row_id": 2, "timestamp": stamp,
             "content": "The music and design could use a fresh approach."],
            ["role": "assistant", "row_id": 3, "timestamp": stamp,
             "content": "Education and language."],
            ["role": "user", "row_id": 4, "timestamp": stamp,
             "content": "My password for the music project is confidential."],
            ["role": "user", "row_id": 5, "timestamp": stamp,
             "content": "I enjoy musical performances."],
            ["role": "user", "row_id": 6, "timestamp": stamp - FeedContextPolicy.maxAge - 1,
             "content": "Education and language."]
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "session_id": "creative-fixture", "profile": "default", "messages": rows
        ])
        let evidence = try FeedContextPolicy.evidence(data, session: "creative-fixture",
            profile: "default", now: now, extractTerms: IdeaContextPlan.terms)
        XCTAssertEqual(Set(evidence.compactMap { $0.source.messageID }), ["row-1", "row-2"])
        XCTAssertEqual(Set(evidence.flatMap { $0.terms }), ["music", "songs", "design"])
        let index = FeedContextIndex.build(evidence, now: now)
        let candidates = IdeaContextPlan.candidates(index, selected: ["creative-fixture"])
        XCTAssertEqual(candidates.map { $0.idea.id }, ["context-creative-v1"])
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidate.revisions.count, 2)
        XCTAssertTrue(candidate.isSupported(by: index, selected: ["creative-fixture"]))
        XCTAssertFalse(candidate.isSupported(by: FeedContextIndex.build(Array(evidence.prefix(1)), now: now),
                                             selected: ["creative-fixture"]))
        XCTAssertTrue(IdeaContextPlan.terms("MUSIC, Design!").contains("design"))
        XCTAssertTrue(IdeaContextPlan.terms("musical").isEmpty)
        XCTAssertTrue(IdeaContextPlan.terms("password for music").isEmpty)
    }

    func testUnrecognizedTopicsCannotBecomePrompts() throws {
        let items = ["one", "two"].map { id in
            FeedContextEvidence(source: FeedSource(kind: .conversation, recordID: "selected", messageID: id),
                                timestamp: .now, revision: id, terms: ["privatephrase", "unrecognized"])
        }
        XCTAssertTrue(IdeaContextPlan.candidates(FeedContextIndex.build(items), selected: ["selected"]).isEmpty)
    }

    func testLegacySnapshotDefaultsToIndependentContextOn() throws {
        struct Legacy: Codable {
            let version: Int
            let owner: FeedOwner
            let dismissed: Set<String>
        }
        let owner = try XCTUnwrap(FeedOwner(server()))
        let data = try JSONEncoder().encode(Legacy(version: 1, owner: owner, dismissed: ["plan-week-v1"]))
        let snapshot = try JSONDecoder().decode(IdeaSnapshot.self, from: data)
        try snapshot.validate(for: owner)
        XCTAssertTrue(snapshot.useConversations)
        XCTAssertNil(snapshot.selectedSessions)
        XCTAssertTrue(snapshot.hasContextSources)
        XCTAssertTrue(snapshot.selected.isEmpty)
        XCTAssertEqual(snapshot.dismissed, ["plan-week-v1"])
        var invalid = snapshot
        invalid.conversationConsent = false
        invalid.selectedSessions = ["first"]
        XCTAssertThrowsError(try invalid.validate(for: owner))
        invalid.selectedSessions = []
        invalid.dismissed.insert("context-creative-v1")
        XCTAssertThrowsError(try invalid.validate(for: owner))
    }

    func testExecutionStateRequiresExactEvidenceAndPreservesTerminalOutcome() throws {
        let target = OutgoingTarget(server: server(), session: "session-a")
        var run = IdeaExecution(id: UUID(), ideaID: "plan-week-v1", target: target, createdAt: .now)
        run.observe(delivery: nil, phase: nil)
        XCTAssertEqual(run.state, .unconfirmed)
        XCTAssertFalse(run.repeatAllowed)
        run.observe(delivery: .waiting, phase: nil)
        XCTAssertEqual(run.state, .waiting)
        run.observe(delivery: .accepted, phase: nil)
        XCTAssertEqual(run.state, .accepted)
        XCTAssertFalse(run.state.terminal)
        run.observe(delivery: nil, phase: .running)
        XCTAssertEqual(run.state, .running)
        run.observe(delivery: nil, phase: .paused)
        XCTAssertEqual(run.state, .paused)
        run.observe(delivery: nil, phase: .unknown)
        XCTAssertEqual(run.state, .unconfirmed)
        run.observe(delivery: nil, phase: .complete)
        XCTAssertEqual(run.state, .finished)
        run.observe(delivery: nil, phase: nil)
        XCTAssertEqual(run.state, .finished)
        run.repeatAllowed = true
        run.observe(delivery: nil, phase: .running)
        XCTAssertFalse(run.repeatAllowed)
        run.observe(delivery: nil, phase: .failed)
        XCTAssertEqual(run.state, .failed)
        run.observe(delivery: nil, phase: .interrupted)
        XCTAssertEqual(run.state, .stopped)
    }

    func testExecutionHistoryRejectsForeignTargetsAndDuplicateIDs() throws {
        let storage = disk()
        let record = server()
        let owner = try XCTUnwrap(FeedOwner(record))
        let target = OutgoingTarget(server: record, session: "session-a")
        let run = IdeaExecution(id: UUID(), ideaID: "plan-week-v1", target: target, createdAt: .now)
        var snapshot = IdeaSnapshot(owner: owner)
        snapshot.executions = [run]
        try storage.save(snapshot, for: owner)
        XCTAssertEqual(try storage.load(owner).history, [run])
        XCTAssertFalse(try storage.load(owner).visible.contains { $0.id == run.ideaID })
        snapshot.executions = [run, run]
        XCTAssertThrowsError(try storage.save(snapshot, for: owner))
        let foreign = OutgoingTarget(server: server(profile: "second"), session: "session-a")
        snapshot.executions = [IdeaExecution(id: UUID(), ideaID: run.ideaID, target: foreign, createdAt: .now)]
        XCTAssertThrowsError(try storage.save(snapshot, for: owner))
        var invalid = run
        invalid.repeatAllowed = true
        snapshot.executions = [invalid]
        XCTAssertThrowsError(try storage.save(snapshot, for: owner))
    }

    #if DEBUG
    @MainActor
    func testStoreRejectsStaleScopeAndRestoresPersistedFeedback() throws {
        let storage = disk()
        let connection = HermesConnection(loadSavedServer: false)
        let first = server()
        let id = try XCTUnwrap(Idea.catalog.first?.id)
        connection.configureForOutboxTest(first, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let store = IdeaStore(disk: storage)
        store.activate(scope)
        XCTAssertTrue(store.setDismissed(id, true, scope: scope, connection: connection))
        XCTAssertFalse(store.setDismissed("unknown", true, scope: scope, connection: connection))
        connection.configureForOutboxTest(server(profile: "second"), connected: true)
        let next = try XCTUnwrap(CocoSettingsScope(connection))
        XCTAssertNil(store.visible(next))
        XCTAssertFalse(store.setDismissed(id, false, scope: scope, connection: connection))
        store.activate(next)
        XCTAssertEqual(store.visible(next)?.visible, Idea.catalog)
        connection.configureForOutboxTest(first, connected: true)
        let restored = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(restored)
        XCTAssertEqual(store.visible(restored)?.dismissed, [id])
        XCTAssertFalse(store.setDismissed(id, false, scope: scope, connection: connection))
        XCTAssertTrue(store.setDismissed(id, false, scope: restored, connection: connection))
        store.activate(nil)
        XCTAssertNil(store.visible(restored))
        XCTAssertNil(store.snapshot)
    }

    @MainActor
    func testIndependentConsentRevocationClearsSelectedSourcesAndContextFeedback() throws {
        let storage = disk()
        let record = server()
        let owner = try XCTUnwrap(FeedOwner(record))
        var persisted = IdeaSnapshot(owner: owner)
        persisted.conversationConsent = true
        persisted.selectedSessions = ["first"]
        persisted.dismissed = ["plan-week-v1", "context-creative-v1"]
        try storage.save(persisted, for: owner)
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(record, connected: true)
        let target = try XCTUnwrap(CocoSettingsScope(connection))
        let store = IdeaStore(disk: storage)
        store.activate(target)
        XCTAssertTrue(store.visible(target)?.useConversations == true)
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertFalse(store.visibleIdeas(target).contains { $0.category == "For you" })
        XCTAssertFalse(store.setSelected("unverified", included: true, scope: target, connection: connection))
        XCTAssertTrue(store.setConsent(false, scope: target, connection: connection))
        let saved = try storage.load(owner)
        XCTAssertFalse(saved.useConversations)
        XCTAssertTrue(saved.selected.isEmpty)
        XCTAssertEqual(saved.dismissed, ["plan-week-v1"])
        XCTAssertTrue(store.candidates.isEmpty)
        XCTAssertTrue(store.contextCatalog.isEmpty)
        XCTAssertEqual(store.contextStatus, .idle)
        XCTAssertTrue(store.setConsent(true, scope: target, connection: connection))
        XCTAssertTrue(store.visible(target)?.selected.isEmpty == true)
    }

    @MainActor
    func testReservationBlocksDuplicatesAcrossRestartAndFailedAdmissionCanRollback() throws {
        let storage = disk()
        let record = server()
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let idea = try XCTUnwrap(Idea.catalog.first)
        let target = OutgoingTarget(server: record, session: "session-a")
        let id = UUID()
        let first = IdeaStore(disk: storage)
        first.activate(scope)
        XCTAssertTrue(first.reserve(idea, id: id, target: target, scope: scope, connection: connection))
        XCTAssertFalse(first.reserve(idea, id: UUID(), target: target, scope: scope, connection: connection))
        let restored = IdeaStore(disk: storage)
        restored.activate(scope)
        XCTAssertFalse(restored.visibleIdeas(scope).contains(idea))
        restored.reconcile(scope: scope, connection: connection) { _ in (nil, nil) }
        XCTAssertEqual(restored.visible(scope)?.history.first?.state, .unconfirmed)
        restored.allowRepeat(id, scope: scope, connection: connection)
        restored.clearFinished(scope: scope, connection: connection)
        XCTAssertFalse(restored.visibleIdeas(scope).contains(idea))
        restored.reconcile(scope: scope, connection: connection) { _ in (nil, .failed) }
        restored.allowRepeat(id, scope: scope, connection: connection)
        XCTAssertTrue(restored.visibleIdeas(scope).contains(idea))
        let next = UUID()
        XCTAssertTrue(restored.reserve(idea, id: next, target: target, scope: scope, connection: connection))
        restored.admission(next, saved: false, scope: scope, connection: connection)
        XCTAssertTrue(restored.visibleIdeas(scope).contains(idea))
        XCTAssertEqual(restored.visible(scope)?.history.count, 1)
        restored.clearFinished(scope: scope, connection: connection)
        XCTAssertTrue(restored.visible(scope)?.history.isEmpty == true)
    }

    @MainActor
    func testExecutionReconciliationRejectsStaleScopeAndRetainsPendingOnClear() throws {
        let storage = disk()
        let record = server()
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let idea = try XCTUnwrap(Idea.catalog.first)
        let target = OutgoingTarget(server: record, session: "session-a")
        let id = UUID()
        let store = IdeaStore(disk: storage)
        store.activate(scope)
        XCTAssertTrue(store.reserve(idea, id: id, target: target, scope: scope, connection: connection))
        store.admission(id, saved: true, scope: scope, connection: connection)
        store.reconcile(scope: scope, connection: connection) { _ in (.accepted, nil) }
        XCTAssertEqual(store.visible(scope)?.history.first?.state, .accepted)
        store.clearFinished(scope: scope, connection: connection)
        XCTAssertEqual(store.visible(scope)?.history.count, 1)
        connection.configureForOutboxTest(server(profile: "second"), connected: true)
        let other = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(other)
        var called = false
        store.reconcile(scope: scope, connection: connection) { _ in
            called = true
            return (nil, .complete)
        }
        XCTAssertFalse(called)
        XCTAssertTrue(store.visible(other)?.history.isEmpty == true)
        XCTAssertEqual(try storage.load(XCTUnwrap(FeedOwner(record))).history.first?.state, .accepted)
    }

    @MainActor
    func testMissingIdentityAndCorruptStorageFailClosed() throws {
        let storage = disk()
        let connection = HermesConnection(loadSavedServer: false)
        let store = IdeaStore(disk: storage)
        connection.configureForOutboxTest(server(installID: nil), connected: true)
        let unknown = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(unknown)
        XCTAssertEqual(store.status, .unidentified)
        XCTAssertNil(store.visible(unknown))
        let record = server()
        let owner = try XCTUnwrap(FeedOwner(record))
        try storage.save(IdeaSnapshot(owner: owner), for: owner)
        try Data("invalid".utf8).write(to: storage.file(for: owner), options: .atomic)
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(scope)
        XCTAssertEqual(store.status, .failed)
        XCTAssertNil(store.visible(scope))
        XCTAssertFalse(store.setDismissed("plan-week-v1", true, scope: scope, connection: connection))
    }

    // Synthetic worker projection acceptance; no model invocation or host sync.
    func testDynamicProposalsUseDistinctContextAndCapabilities() throws {
        let studio = try XCTUnwrap(FeedOwner(server(username: "studio-fixture")))
        let garden = try XCTUnwrap(FeedOwner(server(username: "garden-fixture")))
        let a = try IdeaProposalPolicy.project(IdeaProposalFixtures.batch(owner: studio, musician: true), owner: studio, syntheticPrompt: true)
        let b = try IdeaProposalPolicy.project(IdeaProposalFixtures.batch(owner: garden, musician: false), owner: garden, syntheticPrompt: true)
        let inert = try IdeaProposalPolicy.project(IdeaProposalFixtures.batch(owner: studio, musician: true), owner: studio)
        XCTAssertEqual(inert.first?.prompt, "")
        let first = try XCTUnwrap(a.first)
        let second = try XCTUnwrap(b.first)
        XCTAssertNotEqual(first.title, second.title)
        XCTAssertNotEqual(first.proposal?.semanticKey, second.proposal?.semanticKey)
        XCTAssertNotEqual(first.category, second.category)
        XCTAssertEqual(first.proposal?.sources.map(\.title), ["Studio notes", "EP release goal"])
        XCTAssertEqual(second.proposal?.sources.map(\.title), ["Garden plan", "Volunteer calendar"])
        XCTAssertTrue(first.proposal?.suitability.contains("three unfinished mixes") == true)
        XCTAssertTrue(second.proposal?.suitability.contains("volunteer calendar") == true)
        XCTAssertTrue(first.prompt.contains("Mix, artwork and distribution milestones"))
        XCTAssertTrue(second.prompt.contains("Unfilled dates and suggested follow-up"))
        XCTAssertEqual(first.proposal?.deliverables.count, 2)
        XCTAssertEqual(first.proposal?.ready, true)
        let blocked = try IdeaProposalPolicy.project(IdeaProposalFixtures.batch(owner: garden, musician: false, available: false), owner: garden)
        XCTAssertEqual(blocked.first?.proposal?.ready, false)
        XCTAssertEqual(blocked.first?.proposal?.readiness, "Needs a connection")
    }

    func testDynamicProjectionRejectsForeignOwnerMissingRevisionAndUnknownCapability() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let other = try XCTUnwrap(FeedOwner(server(profile: "second")))
        let batch = IdeaProposalFixtures.batch(owner: owner, musician: true)
        XCTAssertThrowsError(try IdeaProposalPolicy.project(batch, owner: other))
        let missingSource = IdeaProposalBatch(owner: owner, epoch: batch.epoch, sources: Array(batch.sources.dropFirst()),
            capabilities: batch.capabilities, connections: batch.connections, proposals: batch.proposals)
        XCTAssertThrowsError(try IdeaProposalPolicy.project(missingSource, owner: owner))
        let edited = IdeaProposalFixtures.batch(owner: owner, musician: true, revision: "r2")
        let wrongRevision = IdeaProposalBatch(owner: owner, epoch: batch.epoch, sources: edited.sources,
            capabilities: batch.capabilities, connections: batch.connections, proposals: batch.proposals)
        XCTAssertThrowsError(try IdeaProposalPolicy.project(wrongRevision, owner: owner))
        let unknownCapability = IdeaProposalBatch(owner: owner, epoch: batch.epoch, sources: batch.sources,
            capabilities: [], connections: batch.connections, proposals: batch.proposals)
        XCTAssertThrowsError(try IdeaProposalPolicy.project(unknownCapability, owner: owner))
        let repeated = IdeaProposalBatch(owner: owner, epoch: batch.epoch, sources: batch.sources,
            capabilities: batch.capabilities, connections: batch.connections, proposals: batch.proposals + batch.proposals)
        XCTAssertThrowsError(try IdeaProposalPolicy.project(repeated, owner: owner))
        let renamed = IdeaProposalFixtures.batch(owner: owner, musician: true, idOverride: "another-id")
        let similar = IdeaProposalBatch(owner: owner, epoch: batch.epoch, sources: batch.sources,
            capabilities: batch.capabilities, connections: batch.connections, proposals: batch.proposals + renamed.proposals)
        XCTAssertEqual(try IdeaProposalPolicy.project(similar, owner: owner).map(\.id), ["proposal-studio-release"])
    }

    @MainActor
    private func waitForDynamicRefresh(_ store: IdeaStore) async throws {
        for _ in 0..<100 where store.contextStatus == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.contextStatus, .ready)
    }

    @MainActor
    func testDynamicExecutionRequiresFreshVerificationAndBlocksSemanticRepeatsAfterRestart() async throws {
        let storage = disk()
        let record = server(address: "https://ideas-fixture.invalid")
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let target = OutgoingTarget(server: record, session: "session-a")
        var revision = "r1"
        var available = true
        var proposalID = "studio-release"
        let reader: IdeaStore.ProposalReader = { input, _ in
            IdeaProposalFixtures.batch(owner: input.owner, musician: true, available: available,
                                       revision: revision, idOverride: proposalID)
        }
        let store = IdeaStore(disk: storage, proposalReader: reader, allowSyntheticProposalExecution: true)
        store.activate(scope)
        store.refresh(scope: scope, connection: connection, mainKey: nil, includeMessages: true)
        try await waitForDynamicRefresh(store)
        let idea = try XCTUnwrap(store.visibleIdeas(scope).first { $0.proposal != nil })
        XCTAssertTrue(store.visible(scope)?.history.isEmpty == true, "Generation is not execution.")
        XCTAssertFalse(store.reserve(idea, id: UUID(), target: target, scope: scope, connection: connection))
        revision = "r2"
        let staleAccepted = await store.verify(idea, scope: scope, connection: connection)
        XCTAssertFalse(staleAccepted)
        store.refresh(scope: scope, connection: connection, mainKey: nil, includeMessages: true)
        try await waitForDynamicRefresh(store)
        let updated = try XCTUnwrap(store.visibleIdeas(scope).first { $0.proposal != nil })
        available = false
        let revokedAccepted = await store.verify(updated, scope: scope, connection: connection)
        XCTAssertFalse(revokedAccepted)
        available = true
        store.refresh(scope: scope, connection: connection, mainKey: nil, includeMessages: true)
        try await waitForDynamicRefresh(store)
        let ready = try XCTUnwrap(store.visibleIdeas(scope).first { $0.proposal != nil })
        let verified = await store.verify(ready, scope: scope, connection: connection)
        XCTAssertTrue(verified)
        let id = UUID()
        XCTAssertTrue(store.reserve(ready, id: id, target: target, scope: scope, connection: connection))
        XCTAssertFalse(store.reserve(ready, id: UUID(), target: target, scope: scope, connection: connection))
        store.admission(id, saved: true, scope: scope, connection: connection)
        proposalID = "renamed-by-worker"
        let restored = IdeaStore(disk: storage, proposalReader: reader)
        restored.activate(scope)
        restored.refresh(scope: scope, connection: connection, mainKey: nil, includeMessages: true)
        try await waitForDynamicRefresh(restored)
        XCTAssertFalse(restored.visibleIdeas(scope).contains { $0.proposal != nil })
        XCTAssertEqual(restored.visible(scope)?.history.first?.state, .waiting)
        XCTAssertEqual(restored.visible(scope)?.history.first?.semanticKey, "release-checklist")
    }

    func testPersonalizedIdeaBecomesAnEditableDraftOnlyWhenReady() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let ready = try XCTUnwrap(try IdeaProposalPolicy.project(
            IdeaProposalFixtures.batch(owner: owner, musician: true), owner: owner).first)
        XCTAssertEqual(ready.prompt, "", "Nothing is dispatched for the person.")
        let draft = try XCTUnwrap(ready.chatDraft)
        XCTAssertTrue(draft.contains(ready.title) && draft.contains("Mix, artwork and distribution milestones"))
        XCTAssertFalse(draft.contains("three unfinished mixes, and"), "The reason stays in the info section.")
        let blocked = try IdeaProposalPolicy.project(
            IdeaProposalFixtures.batch(owner: owner, musician: true, available: false), owner: owner).first
        XCTAssertNil(blocked?.chatDraft)
        XCTAssertNil(Idea.catalog.first?.chatDraft)
    }

    @MainActor
    func testGeneratedExecutionFailsClosedWithoutTrustedDispatch() async throws {
        for (address, syntheticOptIn) in [("https://ideas-fixture.invalid", false), ("https://one.example", true)] {
            let storage = disk()
            let record = server(address: address)
            let connection = HermesConnection(loadSavedServer: false)
            connection.configureForOutboxTest(record, connected: true)
            let scope = try XCTUnwrap(CocoSettingsScope(connection))
            let store = IdeaStore(disk: storage, proposalReader: { input, _ in
                IdeaProposalFixtures.batch(owner: input.owner, musician: true)
            }, allowSyntheticProposalExecution: syntheticOptIn)
            store.activate(scope)
            store.refresh(scope: scope, connection: connection, mainKey: nil, includeMessages: true)
            try await waitForDynamicRefresh(store)
            let idea = try XCTUnwrap(store.visibleIdeas(scope).first { $0.proposal != nil })
            XCTAssertTrue(idea.proposal?.ready == true)
            XCTAssertFalse(store.generatedExecutionEnabled(scope))
            let verified = await store.verify(idea, scope: scope, connection: connection)
            XCTAssertFalse(verified)
            XCTAssertFalse(store.reserve(idea, id: UUID(), target: OutgoingTarget(server: record, session: "session-a"),
                                         scope: scope, connection: connection))
            XCTAssertTrue(store.visible(scope)?.history.isEmpty == true)
            XCTAssertTrue(store.visibleIdeas(scope).contains { Idea.catalog.contains($0) })
        }
    }

    @MainActor
    func testLegacyIdeaOutboxQuarantinesOnReopenWithoutChangingDeliveryEvidence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ConversationCache(directory: directory)
        let record = server()
        let target = OutgoingTarget(server: record, session: "durable-session")
        var ambiguous = ChatMessage(isUser: true, text: "Let's do it!",
            idea: IdeaQuote(emoji: "📄", title: "Synthetic proposal", excerpt: "Synthetic context"))
        ambiguous.delivery = .waiting
        ambiguous.sentAt = Date(timeIntervalSince1970: 2)
        var ordinary = ChatMessage(isUser: true, text: "Ordinary user request")
        ordinary.delivery = .waiting
        ordinary.sentAt = Date(timeIntervalSince1970: 1)
        var uncertain = ChatMessage(isUser: true, text: "Previously attempted",
            idea: ambiguous.idea)
        uncertain.delivery = .unconfirmed
        uncertain.sentAt = Date(timeIntervalSince1970: 3)
        for (message, text) in [(ordinary, ordinary.text), (ambiguous, "Synthetic generated directive"), (uncertain, uncertain.text)] {
            try cache.saveOutgoing(OutgoingRecord(target: target, message: message, text: text,
                attachments: [], queuedOffline: true), new: true)
        }
        let reopened = ConversationCache(directory: directory)
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(record, connected: true)
        let h = ChatHarness(cache: reopened, connection: connection)
        h.chat.storedKey = "durable-session"
        h.chat.shownID = target.conversation
        h.gateway.canonical = true
        h.gateway.reply = ["status": "queued"]
        h.chat.attachForSubmissionTest()
        await h.settle()
        XCTAssertEqual(h.gateway.calls.filter { $0.method == "prompt.submit" }.count, 1)
        XCTAssertEqual(h.gateway.calls.first(where: { $0.method == "prompt.submit" })?.params["text"] as? String, ordinary.text)
        let saved = try reopened.readOutgoing(ambiguous.id)
        XCTAssertTrue(saved.requiresIdeaReview)
        XCTAssertFalse(saved.canSend(to: target, explicit: true))
        XCTAssertEqual(saved.text, "Synthetic generated directive")
        XCTAssertEqual(saved.message.delivery, .waiting)
        XCTAssertEqual(try reopened.readOutgoing(uncertain.id).message.delivery, .unconfirmed)
        h.chat.retryWaitingOutgoing(ambiguous.id)
        await h.settle()
        XCTAssertEqual(h.gateway.calls.filter { $0.method == "prompt.submit" }.count, 1)
        XCTAssertTrue(h.chat.sessionNotice?.contains("needs review") == true)
    }

    @MainActor
    func testCuratedIdeaAdmissionRequiresExactCatalogBytesAndExplicitOrigin() throws {
        let idea = try XCTUnwrap(Idea.catalog.first)
        let target = OutgoingTarget(server: server(), session: "session-a")
        var message = ChatMessage(isUser: true, text: "Let's do it!",
            idea: IdeaQuote(emoji: idea.emoji, title: idea.title, excerpt: idea.excerpt))
        message.delivery = .waiting
        let admitted = OutgoingRecord(target: target, message: message, text: idea.prompt,
            attachments: [], queuedOffline: true, curatedIdeaID: idea.id)
        XCTAssertTrue(admitted.canSend(to: target, explicit: false))
        let legacy = OutgoingRecord(target: target, message: message, text: idea.prompt,
            attachments: [], queuedOffline: true)
        XCTAssertFalse(legacy.canSend(to: target, explicit: true))
        let altered = OutgoingRecord(target: target, message: message, text: idea.prompt + " extra",
            attachments: [], queuedOffline: true, curatedIdeaID: idea.id)
        XCTAssertFalse(altered.canSend(to: target, explicit: true))
    }

    @MainActor
    func testDynamicFeedbackAndOptOutAreOwnerScopedAndDurable() async throws {
        let storage = disk()
        let record = server()
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        var seen: IdeaProposalRequest?
        let reader: IdeaStore.ProposalReader = { input, _ in
            seen = input
            return IdeaProposalFixtures.batch(owner: input.owner, musician: true)
        }
        let store = IdeaStore(disk: storage, proposalReader: reader)
        store.activate(scope)
        store.refresh(scope: scope, connection: connection, mainKey: nil, includeMessages: true)
        try await waitForDynamicRefresh(store)
        let idea = try XCTUnwrap(store.visibleIdeas(scope).first { $0.proposal != nil })
        XCTAssertTrue(store.markUseful(idea, scope: scope, connection: connection))
        XCTAssertTrue(store.setDismissed(idea.id, true, scope: scope, connection: connection))
        let restored = IdeaStore(disk: storage, proposalReader: reader)
        restored.activate(scope)
        restored.refresh(scope: scope, connection: connection, mainKey: nil, includeMessages: true)
        try await waitForDynamicRefresh(restored)
        XCTAssertEqual(seen?.dismissedKeys, ["release-checklist"])
        XCTAssertEqual(seen?.usefulKeys, ["release-checklist"])
        XCTAssertFalse(restored.visibleIdeas(scope).contains { $0.proposal != nil })
        XCTAssertTrue(restored.setDismissed(idea.id, false, scope: scope, connection: connection))
        XCTAssertTrue(restored.visibleIdeas(scope).contains(idea))
        XCTAssertTrue(restored.setConsent(false, scope: scope, connection: connection))
        XCTAssertTrue(restored.proposals.isEmpty)
        XCTAssertTrue(restored.visible(scope)?.dismissedKeys.isEmpty == true)
        XCTAssertTrue(restored.visible(scope)?.usefulProposalKeys == nil)
        connection.configureForOutboxTest(server(profile: "second"), connected: true)
        let other = try XCTUnwrap(CocoSettingsScope(connection))
        restored.activate(other)
        XCTAssertTrue(restored.visible(other)?.useConversations == true)
        XCTAssertFalse(restored.markUseful(idea, scope: scope, connection: connection))
    }
    #endif
}
