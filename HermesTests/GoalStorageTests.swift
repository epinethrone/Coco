import XCTest
@testable import Hermes

final class GoalStorageTests: XCTestCase {
    private func server(address: String = "https://one.example", username: String = "alice",
                        installID: String? = "install-a", profile: String = "default") -> StoredHermesServer {
        StoredHermesServer(address: address, username: username, password: "fixture",
                           installID: installID, version: nil, profile: profile)
    }

    private func disk() -> GoalDisk {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return GoalDisk(directory: directory)
    }

    private func goal(kind: GoalKind = .objective) -> GoalItem {
        GoalItem(title: "Learn a song", detail: "Practice in small sessions", kind: kind, category: "Learning",
                 milestones: [GoalMilestone(title: "Learn the chorus")])
    }

    func testCurrentGoalCategoriesPreserveLegacyRecords() throws {
        XCTAssertEqual(GoalItem.categories, ["Health", "Relationships", "Finance", "Career", "Interests", "Productivity", "Something else"])
        for category in GoalItem.categories + ["Personal growth", "Learning", "Work", "Creative projects", "Everyday life", "Other"] {
            XCTAssertTrue(GoalItem.validCategory(category))
            try GoalItem(title: "Example", detail: "Plan", kind: .objective, category: category).validate()
        }
        XCTAssertFalse(GoalItem.validCategory("Unknown"))
    }

    func testFreshStoreIsEmptyAndConfirmedPlanSurvivesRestart() throws {
        let storage = disk()
        let owner = try XCTUnwrap(FeedOwner(server()))
        var snapshot = try storage.load(owner)
        XCTAssertTrue(snapshot.items.isEmpty)
        var item = goal()
        try item.record("Plan confirmed")
        try snapshot.insert(item)
        try storage.save(snapshot, for: owner)
        XCTAssertEqual(try storage.load(owner).items, [item])
        XCTAssertEqual(try storage.load(owner).items.first?.id, item.id)
        XCTAssertThrowsError(try snapshot.insert(item))
    }

    func testOwnerIsolationAndServerRemoval() throws {
        let storage = disk()
        let owners = try [server(), server(username: "bob"), server(installID: "different"),
                          server(profile: "second"), server(address: "https://two.example")]
            .map { try XCTUnwrap(FeedOwner($0)) }
        for owner in owners {
            XCTAssertTrue(try storage.load(owner).items.isEmpty)
            try storage.save(GoalSnapshot(owner: owner, items: [goal()]), for: owner)
        }
        try storage.removeServer(owners[0].account.address)
        try storage.removeServer(owners[0].account.address)
        for owner in owners.dropLast() { XCTAssertTrue(try storage.load(owner).items.isEmpty) }
        XCTAssertEqual(try storage.load(try XCTUnwrap(owners.last)).items.count, 1)
    }

    func testProgressCompletionAndReopenPersistWithoutAutomaticCompletion() throws {
        let storage = disk()
        let owner = try XCTUnwrap(FeedOwner(server()))
        var snapshot = GoalSnapshot(owner: owner, items: [goal(kind: .tracking)])
        let initial = try XCTUnwrap(snapshot.items.first)
        try snapshot.update(initial) { try $0.toggleMilestone(initial.milestones[0].id) }
        XCTAssertEqual(snapshot.items[0].status, .active)
        let afterStep = snapshot.items[0]
        try snapshot.update(afterStep) { try $0.changeStatus(.paused) }
        let paused = snapshot.items[0]
        try snapshot.update(paused) { try $0.changeStatus(.completed) }
        try storage.save(snapshot, for: owner)
        var loaded = try storage.load(owner)
        XCTAssertEqual(loaded.items[0].status, .completed)
        XCTAssertTrue(loaded.items[0].milestones[0].completed)
        let completed = loaded.items[0]
        try loaded.update(completed) { try $0.changeStatus(.active) }
        try storage.save(loaded, for: owner)
        XCTAssertEqual(try storage.load(owner).items[0].history.map(\.text),
                       ["Completed milestone: Learn the chorus", "Marked paused", "Marked completed", "Reopened"])
    }

    func testStaleEditsAndDeletionCannotAffectChangedPlan() throws {
        let owner = try XCTUnwrap(FeedOwner(server()))
        let item = goal()
        var snapshot = GoalSnapshot(owner: owner, items: [item])
        try snapshot.update(item) { try $0.record("An update") }
        XCTAssertThrowsError(try snapshot.update(item) { try $0.changeStatus(.completed) })
        XCTAssertThrowsError(try snapshot.delete(item))
        XCTAssertEqual(snapshot.items[0].status, .active)
        let current = snapshot.items[0]
        XCTAssertThrowsError(try snapshot.update(current) { $0.title = "" })
        XCTAssertEqual(snapshot.items[0], current)
        try snapshot.delete(current)
        XCTAssertTrue(snapshot.items.isEmpty)
    }

    func testRejectsWrongOwnerDuplicateAndCorruption() throws {
        let storage = disk()
        let owner = try XCTUnwrap(FeedOwner(server()))
        let other = try XCTUnwrap(FeedOwner(server(profile: "second")))
        let item = goal()
        XCTAssertThrowsError(try storage.save(GoalSnapshot(owner: other), for: owner))
        XCTAssertThrowsError(try storage.save(GoalSnapshot(version: 2, owner: owner), for: owner))
        XCTAssertThrowsError(try storage.save(GoalSnapshot(owner: owner, items: [item, item]), for: owner))
        var invalid = item
        invalid.title = " "
        XCTAssertThrowsError(try storage.save(GoalSnapshot(owner: owner, items: [invalid]), for: owner))
        try storage.save(GoalSnapshot(owner: owner, items: [item]), for: owner)
        let corrupt = Data("invalid".utf8)
        try corrupt.write(to: storage.file(for: owner))
        XCTAssertThrowsError(try storage.load(owner))
        XCTAssertEqual(try Data(contentsOf: storage.file(for: owner)), corrupt)
        XCTAssertNil(FeedOwner(server(installID: nil)))
    }

    func testProfileLifecycleBlockerRequiresRemovalOfLocalGoals() throws {
        let storage = disk()
        let record = server()
        let owner = try XCTUnwrap(FeedOwner(server(profile: "second")))
        XCTAssertNil(storage.profileLifecycleBlocker(server: record, profile: "second"))
        try storage.save(GoalSnapshot(owner: owner, items: [goal()]), for: owner)
        XCTAssertNotNil(storage.profileLifecycleBlocker(server: record, profile: "second"))
        XCTAssertNil(storage.profileLifecycleBlocker(server: record, profile: "third"))
        try storage.save(GoalSnapshot(owner: owner), for: owner)
        XCTAssertNil(storage.profileLifecycleBlocker(server: record, profile: "second"))
    }

    func testMilestoneAndHistoryBounds() throws {
        var item = goal()
        item.history = (0..<200).map { GoalProgress(text: "Update \($0)") }
        XCTAssertThrowsError(try item.changeStatus(.completed))
        XCTAssertEqual(item.status, .active)
        XCTAssertThrowsError(try item.toggleMilestone(item.milestones[0].id))
        XCTAssertFalse(item.milestones[0].completed)
        item.milestones = (0..<31).map { GoalMilestone(title: "Step \($0)") }
        XCTAssertThrowsError(try item.validate())
    }

#if DEBUG
    @MainActor
    func testStoreRejectsStaleScopeAndRestoresGoals() throws {
        let storage = disk()
        let connection = HermesConnection(loadSavedServer: false)
        let record = server()
        let item = goal()
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let store = GoalStore(disk: storage)
        store.activate(scope)
        XCTAssertTrue(store.mutate(scope, connection: connection) { try $0.insert(item) })
        connection.configureForOutboxTest(server(profile: "second"), connected: true)
        let other = try XCTUnwrap(CocoSettingsScope(connection))
        XCTAssertNil(store.visible(other))
        XCTAssertFalse(store.mutate(scope, connection: connection) { try $0.delete(item) })
        store.activate(other)
        XCTAssertEqual(store.visible(other)?.items, [])
        connection.configureForOutboxTest(record, connected: true)
        let restored = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(restored)
        XCTAssertEqual(store.visible(restored)?.items, [item])
        XCTAssertFalse(store.mutate(scope, connection: connection) { try $0.delete(item) })
        XCTAssertTrue(store.mutate(restored, connection: connection) { try $0.delete(item) })
        store.activate(nil)
        XCTAssertNil(store.visible(restored))
        XCTAssertEqual(try storage.load(try XCTUnwrap(FeedOwner(record))).items, [])
    }

    @MainActor
    func testMissingIdentityAndCorruptStorageFailClosed() throws {
        let storage = disk()
        let connection = HermesConnection(loadSavedServer: false)
        let store = GoalStore(disk: storage)
        connection.configureForOutboxTest(server(installID: nil), connected: true)
        let unknown = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(unknown)
        XCTAssertEqual(store.status, .unidentified)
        XCTAssertNil(store.visible(unknown))
        let record = server()
        let owner = try XCTUnwrap(FeedOwner(record))
        try storage.save(GoalSnapshot(owner: owner), for: owner)
        try Data("invalid".utf8).write(to: storage.file(for: owner), options: .atomic)
        connection.configureForOutboxTest(record, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(scope)
        XCTAssertEqual(store.status, .failed)
        XCTAssertNil(store.visible(scope))
        XCTAssertFalse(store.mutate(scope, connection: connection) { try $0.insert(goal()) })
    }
#endif
}
