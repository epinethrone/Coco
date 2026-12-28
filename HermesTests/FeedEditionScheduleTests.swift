import XCTest
@testable import Hermes

final class FeedEditionScheduleTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let amsterdam = TimeZone(identifier: "Europe/Amsterdam")!

    private func date(_ value: String) -> Date {
        ISO8601DateFormatter().date(from: value)!
    }

    private func snapshot(enabledAt: Date) throws -> FeedSnapshot {
        let server = StoredHermesServer(address: "https://one.example", username: "test", password: "",
                                        installID: "one", version: nil, profile: "default")
        var value = FeedSnapshot(owner: try XCTUnwrap(FeedOwner(server)))
        value.preferences.useConversationContext = true
        value.preferences.selectedContextSessions = ["chat-a"]
        value.preferences.automaticEditionsEnabledAt = enabledAt
        return value
    }

    func testSlotsUseLocalClockAndDaylightSaving() {
        let winter = FeedEditionSchedule.slots(on: date("2026-12-16T12:00:00Z"), timeZone: amsterdam)
        XCTAssertEqual(winter.map(\.slot), [.morning, .midday, .evening])
        XCTAssertEqual(winter.map(\.plannedAt), [
            date("2026-12-16T07:00:00Z"), date("2026-12-16T12:00:00Z"), date("2026-12-16T18:00:00Z")
        ])
        let summer = FeedEditionSchedule.slots(on: date("2026-03-29T12:00:00Z"), timeZone: amsterdam)
        XCTAssertEqual(summer.map(\.plannedAt), [
            date("2026-03-29T06:00:00Z"), date("2026-03-29T11:00:00Z"), date("2026-03-29T17:00:00Z")
        ])
    }

    func testDisabledAndNewlyEnabledNeverBackfillUnconsentedSlots() {
        let now = date("2026-12-16T15:00:00Z")
        XCTAssertNil(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: nil, attempts: []))
        XCTAssertNil(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: now, attempts: []))
        XCTAssertEqual(FeedEditionSchedule.next(now: now, timeZone: utc, enabledAt: now, attempts: [])?.slot, .evening)
    }

    func testCatchUpOnlyLatestMissedSlotAndNotEarlierOnSameDay() throws {
        let enabled = date("2026-12-14T00:00:00Z")
        let now = date("2026-12-16T20:00:00Z")
        var value = try snapshot(enabledAt: enabled)
        let slot = try XCTUnwrap(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: enabled, attempts: []))
        XCTAssertEqual(slot.slot, .evening)
        let run = UUID()
        try FeedEditionSchedule.reserve(slot, run: run, now: now, into: &value)
        FeedEditionSchedule.finish(run: run, outcome: .unchanged, now: now, into: &value)
        XCTAssertNil(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: enabled, attempts: value.scheduleAttempts ?? []))
        XCTAssertEqual(FeedEditionSchedule.next(now: now, timeZone: utc, enabledAt: enabled, attempts: value.scheduleAttempts ?? [])?.plannedAt,
                       date("2026-12-17T08:00:00Z"))
    }

    func testTransientFailureRetriesSameSlotWithBoundedBackoffAndStaleRunFence() throws {
        let enabled = date("2026-12-16T00:00:00Z")
        let start = date("2026-12-16T09:00:00Z")
        var value = try snapshot(enabledAt: enabled)
        let slot = try XCTUnwrap(FeedEditionSchedule.due(now: start, timeZone: utc, enabledAt: enabled, attempts: []))
        let first = UUID()
        try FeedEditionSchedule.reserve(slot, run: first, now: start, into: &value)
        FeedEditionSchedule.finish(run: first, outcome: .failed, now: start, into: &value)
        XCTAssertNil(FeedEditionSchedule.due(now: start.addingTimeInterval(119), timeZone: utc, enabledAt: enabled, attempts: value.scheduleAttempts ?? []))
        let secondTime = start.addingTimeInterval(120)
        XCTAssertEqual(FeedEditionSchedule.due(now: secondTime, timeZone: utc, enabledAt: enabled, attempts: value.scheduleAttempts ?? []), slot)
        let second = UUID()
        try FeedEditionSchedule.reserve(slot, run: second, now: secondTime, into: &value)
        XCTAssertEqual(value.scheduleAttempts?.count, 1)
        XCTAssertEqual(value.scheduleAttempts?.last?.retryCount, 1)
        FeedEditionSchedule.finish(run: first, outcome: .generated, now: secondTime, into: &value)
        XCTAssertEqual(value.scheduleAttempts?.last?.outcome, .running)
        FeedEditionSchedule.finish(run: second, outcome: .failed, now: secondTime, into: &value)
        value = try JSONDecoder().decode(FeedSnapshot.self, from: JSONEncoder().encode(value))
        XCTAssertNil(FeedEditionSchedule.due(now: secondTime.addingTimeInterval(599), timeZone: utc, enabledAt: enabled, attempts: value.scheduleAttempts ?? []))
        let thirdTime = secondTime.addingTimeInterval(600)
        let third = UUID()
        try FeedEditionSchedule.reserve(slot, run: third, now: thirdTime, into: &value)
        XCTAssertEqual(value.scheduleAttempts?.last?.retryCount, 2)
        FeedEditionSchedule.finish(run: third, outcome: .failed, now: thirdTime, into: &value)
        XCTAssertNil(FeedEditionSchedule.due(now: thirdTime.addingTimeInterval(1200), timeZone: utc, enabledAt: enabled, attempts: value.scheduleAttempts ?? []))
        XCTAssertEqual(FeedEditionSchedule.due(now: date("2026-12-16T13:00:00Z"), timeZone: utc, enabledAt: enabled, attempts: value.scheduleAttempts ?? [])?.slot, .midday)
    }

    func testBeforeMorningCatchesUpPreviousEveningOnly() {
        let now = date("2026-12-17T06:00:00Z")
        let slot = FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: date("2026-12-14T00:00:00Z"), attempts: [])
        XCTAssertEqual(slot?.plannedAt, date("2026-12-16T19:00:00Z"))
    }

    func testReservationPersistsFailureAndCancellationWithoutDuplicate() throws {
        let enabled = date("2026-12-16T00:00:00Z")
        let now = date("2026-12-16T09:00:00Z")
        var value = try snapshot(enabledAt: enabled)
        let slot = try XCTUnwrap(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: enabled, attempts: []))
        let run = UUID()
        try FeedEditionSchedule.reserve(slot, run: run, now: now, into: &value)
        XCTAssertThrowsError(try FeedEditionSchedule.reserve(slot, run: UUID(), now: now, into: &value))
        FeedEditionSchedule.finish(run: UUID(), outcome: .generated, now: now, into: &value)
        XCTAssertEqual(value.scheduleAttempts?.last?.outcome, .running)
        FeedEditionSchedule.finish(run: run, outcome: .cancelled, now: now, into: &value)
        let restored = try JSONDecoder().decode(FeedSnapshot.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(restored.scheduleAttempts?.last?.outcome, .cancelled)
        XCTAssertNil(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: enabled, attempts: restored.scheduleAttempts ?? []))
        XCTAssertEqual(FeedEditionSchedule.due(now: date("2026-12-16T13:00:00Z"), timeZone: utc,
                                               enabledAt: enabled, attempts: restored.scheduleAttempts ?? [])?.slot, .midday)
    }

    func testClockRollbackAndTimezoneChangeCannotRepeatSameLocalSlot() throws {
        let enabled = date("2026-12-15T00:00:00Z")
        let now = date("2026-12-16T14:00:00Z")
        var value = try snapshot(enabledAt: enabled)
        let slot = try XCTUnwrap(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: enabled, attempts: []))
        try FeedEditionSchedule.reserve(slot, run: UUID(), now: now, into: &value)
        let attempts = value.scheduleAttempts ?? []
        XCTAssertNil(FeedEditionSchedule.due(now: now, timeZone: amsterdam, enabledAt: enabled, attempts: attempts))
        XCTAssertNil(FeedEditionSchedule.due(now: date("2026-12-16T09:00:00Z"), timeZone: utc, enabledAt: enabled, attempts: attempts))
    }

    func testReservationRequiresEnabledContextAndSources() throws {
        let enabled = date("2026-12-16T00:00:00Z")
        let now = date("2026-12-16T09:00:00Z")
        var value = try snapshot(enabledAt: enabled)
        let slot = try XCTUnwrap(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: enabled, attempts: []))
        var automatic = value
        automatic.preferences.selectedContextSessions = nil
        try FeedEditionSchedule.reserve(slot, run: UUID(), now: now, into: &automatic)
        XCTAssertEqual(automatic.scheduleAttempts?.count, 1)
        value.preferences.selectedContextSessions = []
        XCTAssertThrowsError(try FeedEditionSchedule.reserve(slot, run: UUID(), now: now, into: &value))
        value.preferences.selectedContextSessions = ["chat-a"]
        value.preferences.useConversationContext = false
        XCTAssertThrowsError(try FeedEditionSchedule.reserve(slot, run: UUID(), now: now, into: &value))
        XCTAssertNil(value.scheduleAttempts)
    }

    #if DEBUG
    @MainActor
    func testAutomaticDefaultIsOwnerScopedAndRevocationDisablesIt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = FeedDisk(directory: folder)
        let connection = HermesConnection(loadSavedServer: false)
        var server = StoredHermesServer(address: "https://one.example", username: "test", password: "",
                                        installID: "one", version: nil, profile: "default")
        let owner = try XCTUnwrap(FeedOwner(server))
        var value = FeedSnapshot(owner: owner)
        try disk.save(value, for: owner)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let store = FeedStore(disk: disk)
        store.activate(scope)
        XCTAssertNotNil(store.visible(scope)?.preferences.automaticEditionsEnabledAt)
        store.setAutomaticEditions(false, scope: scope, connection: connection)
        XCTAssertNil(try disk.load(owner).preferences.automaticEditionsEnabledAt)
        store.activate(scope)
        XCTAssertNil(store.visible(scope)?.preferences.automaticEditionsEnabledAt)
        store.setAutomaticEditions(true, scope: scope, connection: connection)
        XCTAssertNotNil(try disk.load(owner).preferences.automaticEditionsEnabledAt)
        value = try disk.load(owner)
        value.preferences.useConversationContext = true
        value.preferences.selectedContextSessions = ["chat-a"]
        try disk.save(value, for: owner)
        store.activate(scope)
        store.setAutomaticEditions(true, scope: scope, connection: connection)
        XCTAssertNotNil(try disk.load(owner).preferences.automaticEditionsEnabledAt)
        store.activate(scope)
        XCTAssertNotNil(store.visible(scope)?.preferences.automaticEditionsEnabledAt)
        server.profile = "other"
        connection.configureForOutboxTest(server, connected: true)
        store.setAutomaticEditions(false, scope: scope, connection: connection)
        XCTAssertNotNil(try disk.load(owner).preferences.automaticEditionsEnabledAt)
        let otherScope = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(otherScope)
        XCTAssertNotNil(store.visible(otherScope)?.preferences.automaticEditionsEnabledAt)
        server.profile = "default"
        connection.configureForOutboxTest(server, connected: true)
        let restored = try XCTUnwrap(CocoSettingsScope(connection))
        store.activate(restored)
        XCTAssertTrue(store.setConversationConsent(false, scope: restored, connection: connection))
        XCTAssertNil(try disk.load(owner).preferences.automaticEditionsEnabledAt)
    }

    @MainActor
    func testInterruptedAutomaticRunRecoversPersistedOutcome() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = FeedDisk(directory: folder)
        let enabled = date("2026-12-16T00:00:00Z")
        let now = date("2026-12-16T09:00:00Z")
        var value = try snapshot(enabledAt: enabled)
        let slot = try XCTUnwrap(FeedEditionSchedule.due(now: now, timeZone: utc, enabledAt: enabled, attempts: []))
        let run = UUID()
        try FeedEditionSchedule.reserve(slot, run: run, now: now, into: &value)
        value.generation.runID = run
        value.generation.status = .generating
        try disk.save(value, for: value.owner)
        let server = StoredHermesServer(address: "https://one.example", username: "test", password: "",
                                        installID: "one", version: nil, profile: "default")
        let connection = HermesConnection(loadSavedServer: false)
        connection.configureForOutboxTest(server, connected: true)
        let scope = try XCTUnwrap(CocoSettingsScope(connection))
        let store = FeedStore(disk: disk)
        store.activate(scope)
        XCTAssertEqual(store.visible(scope)?.scheduleAttempts?.last?.outcome, .failed)
        XCTAssertEqual(store.visible(scope)?.generation.status, .failed)
        XCTAssertNil(store.visible(scope)?.generation.runID)
    }
    #endif
}
