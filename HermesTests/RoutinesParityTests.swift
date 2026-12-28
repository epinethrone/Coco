import XCTest
@testable import Hermes

/// Routines parity: schedules, time zones and DST, internal worker
/// isolation, explicit activation, trigger semantics, run history and
/// scope fencing. Pure policy tests; they do not exercise a live host.
@MainActor
final class RoutinesParityTests: XCTestCase {
    private let amsterdam = TimeZone(identifier: "Europe/Amsterdam")!
    private let newYork = TimeZone(identifier: "America/New_York")!

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func record(_ fields: [String: Any]) -> RoutineRecord {
        var row: [String: Any] = ["id": "job-1", "name": "Morning brief", "prompt": "Summarise my day",
                                  "schedule": ["kind": "cron", "expr": "0 9 * * *", "display": "0 9 * * *"],
                                  "enabled": true, "deliver": "local", "timezone": "Europe/Amsterdam"]
        for (key, value) in fields { row[key] = value }
        return RoutineRecord.parse(row)!
    }

    private func spec(_ draft: RoutineDraft, now: Date) -> RoutineScheduleSpec {
        guard case .success(let spec) = draft.validate(targets: [.local], now: now) else {
            XCTFail("draft should validate"); fatalError()
        }
        return spec
    }

    // MARK: One-shot and recurring schedules

    func testOneShotSendsExplicitOffsetInPinnedZone() throws {
        var schedule = RoutineSchedule()
        schedule.kind = .once
        schedule.once = RoutineWallClock(year: 2026, month: 12, day: 20, hour: 9, minute: 30)
        let result = RoutineScheduleFormatter.validate(schedule, timeZoneID: "Europe/Amsterdam",
                                                       now: date("2026-12-17T12:00:00Z"))
        let spec = try result.get()
        XCTAssertEqual(spec.hostSchedule, "2026-12-20T09:30:00+01:00")
        XCTAssertEqual(spec.nextRuns, [date("2026-12-20T08:30:00Z")])
        XCTAssertFalse(spec.isRecurring)
        XCTAssertEqual(spec.summary, "Once on Sun 20 Dec 2026 at 9:30am")
    }

    func testOneShotInThePastIsRejected() {
        var schedule = RoutineSchedule()
        schedule.kind = .once
        schedule.once = RoutineWallClock(year: 2026, month: 12, day: 1, hour: 9, minute: 0)
        XCTAssertEqual(RoutineScheduleFormatter.validate(schedule, timeZoneID: "Europe/Amsterdam",
                                                         now: date("2026-12-17T12:00:00Z")),
                       .failure(.oneShotInPast))
    }

    func testRecurringCalendarSchedulesBuildCronAndReadableText() throws {
        let now = date("2026-12-17T12:00:00Z") // Thursday
        var schedule = RoutineSchedule(kind: .daily, hour: 9, minute: 0)
        var spec = try RoutineScheduleFormatter.validate(schedule, timeZoneID: "Europe/Amsterdam", now: now).get()
        XCTAssertEqual(spec.hostSchedule, "0 9 * * *")
        XCTAssertEqual(spec.summary, "Every day at 9:00am")
        XCTAssertEqual(spec.nextRuns, [date("2026-12-18T08:00:00Z"), date("2026-12-19T08:00:00Z"), date("2026-12-20T08:00:00Z")])

        schedule = RoutineSchedule(kind: .weekdays, hour: 16, minute: 15)
        spec = try RoutineScheduleFormatter.validate(schedule, timeZoneID: "Europe/Amsterdam", now: now).get()
        XCTAssertEqual(spec.hostSchedule, "15 16 * * 1-5")
        XCTAssertEqual(spec.summary, "Weekdays at 4:15pm")
        XCTAssertEqual(spec.nextRuns.first, date("2026-12-17T15:15:00Z"))
        XCTAssertEqual(spec.nextRuns[1], date("2026-12-18T15:15:00Z"))
        XCTAssertEqual(spec.nextRuns[2], date("2026-12-21T15:15:00Z"), "Skips the weekend")

        schedule = RoutineSchedule(kind: .weekly, hour: 9, minute: 0, weekday: 1)
        spec = try RoutineScheduleFormatter.validate(schedule, timeZoneID: "Europe/Amsterdam", now: now).get()
        XCTAssertEqual(spec.hostSchedule, "0 9 * * 1")
        XCTAssertEqual(spec.summary, "Every Monday at 9:00am")

        schedule = RoutineSchedule(kind: .monthly, hour: 7, minute: 5, dayOfMonth: 31)
        spec = try RoutineScheduleFormatter.validate(schedule, timeZoneID: "Europe/Amsterdam", now: now).get()
        XCTAssertEqual(spec.hostSchedule, "5 7 31 * *")
        XCTAssertEqual(spec.summary, "Monthly on the 31st at 7:05am, skipping shorter months")
        XCTAssertEqual(spec.nextRuns.first, date("2026-12-31T06:05:00Z"))
        XCTAssertEqual(spec.nextRuns[1], date("2027-01-31T06:05:00Z"), "February has no 31st")
    }

    func testIntervalIsRecurringAndUsesHostDurationForm() throws {
        let now = date("2026-12-17T12:00:00Z")
        let spec = try RoutineScheduleFormatter.validate(RoutineSchedule(kind: .interval, intervalMinutes: 45),
                                                         timeZoneID: "UTC", now: now).get()
        XCTAssertEqual(spec.hostSchedule, "every 45m")
        XCTAssertTrue(spec.isRecurring)
        XCTAssertTrue(spec.previewIsApproximate)
        XCTAssertEqual(spec.summary, "Every 45 minutes")
        XCTAssertEqual(RoutineScheduleFormatter.intervalLabel(minutes: 120), "Every 2 hours")
        XCTAssertEqual(RoutineScheduleFormatter.intervalLabel(minutes: 1440), "Every day")
    }

    func testCustomCronSupportsListsRangesStepsAndNames() throws {
        let now = date("2026-12-17T12:00:00Z")
        var schedule = RoutineSchedule(kind: .custom, cronExpression: "*/30 8-9 * * MON-FRI")
        let spec = try RoutineScheduleFormatter.validate(schedule, timeZoneID: "UTC", now: now).get()
        XCTAssertEqual(spec.nextRuns, [date("2026-12-18T08:00:00Z"), date("2026-12-18T08:30:00Z"), date("2026-12-18T09:00:00Z")])
        schedule.cronExpression = "0 9 * * 7"
        XCTAssertEqual(try RoutineScheduleFormatter.validate(schedule, timeZoneID: "UTC", now: now).get().nextRuns.first,
                       date("2026-12-20T09:00:00Z"), "7 is Sunday")
        XCTAssertEqual(RoutineScheduleFormatter.describeCron("0 9 * * 1-5"), "Weekdays at 9:00am")
        XCTAssertEqual(RoutineScheduleFormatter.describeCron("*/15 * * * *"), "Every 15 minutes")
        XCTAssertNil(RoutineScheduleFormatter.describeCron("0 */4 * * *"), "No guessed description")
    }

    func testInvalidSchedulesAreRejectedBeforeReachingTheHost() {
        let now = date("2026-12-17T12:00:00Z")
        for expression in ["0 9 * *", "61 9 * * *", "0 24 * * *", "0 9 32 * *", "0 9 * 13 *", "*/0 * * * *",
                           "0 9-7 * * *", "tomorrow", "", "0 9 * * * *", "0,,5 9 * * *"] {
            let result = RoutineScheduleFormatter.validate(RoutineSchedule(kind: .custom, cronExpression: expression),
                                                           timeZoneID: "UTC", now: now)
            guard case .failure = result else { return XCTFail("\(expression) must be rejected") }
        }
        XCTAssertEqual(RoutineScheduleFormatter.validate(RoutineSchedule(kind: .custom, cronExpression: "0 9 31 2 *"),
                                                         timeZoneID: "UTC", now: now), .failure(.neverRuns))
        XCTAssertEqual(RoutineScheduleFormatter.validate(RoutineSchedule(kind: .interval, intervalMinutes: 0),
                                                         timeZoneID: "UTC", now: now), .failure(.intervalOutOfRange))
        XCTAssertEqual(RoutineScheduleFormatter.validate(RoutineSchedule(kind: .daily, hour: 24),
                                                         timeZoneID: "UTC", now: now), .failure(.invalidTime))
        XCTAssertEqual(RoutineScheduleFormatter.validate(RoutineSchedule(kind: .monthly, dayOfMonth: 0),
                                                         timeZoneID: "UTC", now: now), .failure(.invalidDayOfMonth))
    }

    // MARK: Time zones and DST

    func testUnknownTimeZoneIsRejected() {
        XCTAssertEqual(RoutineScheduleFormatter.validate(RoutineSchedule(kind: .daily), timeZoneID: "Mars/Olympus",
                                                         now: date("2026-12-17T12:00:00Z")),
                       .failure(.invalidTimeZone("Mars/Olympus")))
        XCTAssertNotNil(RoutineScheduleFormatter.timeZone("Asia/Kolkata"))
        XCTAssertNil(RoutineScheduleFormatter.timeZone("GMT+5"), "Offsets are not IANA keys")
    }

    func testSameWallClockLandsOnDifferentInstantsPerZone() throws {
        let now = date("2026-12-17T00:00:00Z")
        let schedule = RoutineSchedule(kind: .daily, hour: 9, minute: 0)
        let ams = try RoutineScheduleFormatter.validate(schedule, timeZoneID: "Europe/Amsterdam", now: now).get()
        let nyc = try RoutineScheduleFormatter.validate(schedule, timeZoneID: "America/New_York", now: now).get()
        XCTAssertEqual(ams.nextRuns.first, date("2026-12-17T08:00:00Z"))
        XCTAssertEqual(nyc.nextRuns.first, date("2026-12-17T14:00:00Z"))
    }

    func testDailyScheduleKeepsWallClockAcrossSpringForward() throws {
        // Europe/Amsterdam moves from +01:00 to +02:00 on 28 Mar 2027.
        let spec = try RoutineScheduleFormatter.validate(RoutineSchedule(kind: .daily, hour: 9, minute: 0),
                                                         timeZoneID: "Europe/Amsterdam",
                                                         now: date("2027-03-27T00:00:00Z")).get()
        XCTAssertEqual(spec.nextRuns, [date("2027-03-27T08:00:00Z"), date("2027-03-28T07:00:00Z"), date("2027-03-29T07:00:00Z")])
        XCTAssertTrue(spec.notes.isEmpty)
    }

    func testSpringForwardGapIsReportedAndOneShotInGapIsRejected() throws {
        let gap = RoutineWallClock(year: 2027, month: 3, day: 28, hour: 2, minute: 30)
        XCTAssertEqual(RoutineWallClockResolution.resolve(gap, in: amsterdam), .nonexistent)

        var once = RoutineSchedule(kind: .once)
        once.once = gap
        XCTAssertEqual(RoutineScheduleFormatter.validate(once, timeZoneID: "Europe/Amsterdam", now: date("2027-03-01T00:00:00Z")),
                       .failure(.nonexistentLocalTime))

        let daily = try RoutineScheduleFormatter.validate(RoutineSchedule(kind: .daily, hour: 2, minute: 30),
                                                          timeZoneID: "Europe/Amsterdam",
                                                          now: date("2027-03-27T12:00:00Z")).get()
        XCTAssertEqual(daily.notes, [.skippedLocalTime(gap)])
        XCTAssertEqual(daily.nextRuns.first, date("2027-03-29T00:30:00Z"), "No invented run inside the gap")
    }

    func testFallBackFoldUsesFirstOccurrenceAndSaysSo() throws {
        // Amsterdam repeats 02:00-03:00 on 31 Oct 2027.
        let fold = RoutineWallClock(year: 2027, month: 10, day: 31, hour: 2, minute: 30)
        XCTAssertEqual(RoutineWallClockResolution.resolve(fold, in: amsterdam),
                       .ambiguous(first: date("2027-10-31T00:30:00Z"), second: date("2027-10-31T01:30:00Z")))
        var once = RoutineSchedule(kind: .once)
        once.once = fold
        let spec = try RoutineScheduleFormatter.validate(once, timeZoneID: "Europe/Amsterdam",
                                                         now: date("2027-10-01T00:00:00Z")).get()
        XCTAssertEqual(spec.hostSchedule, "2027-10-31T02:30:00+02:00")
        XCTAssertEqual(spec.notes, [.repeatedLocalTime(fold)])

        let daily = try RoutineScheduleFormatter.validate(RoutineSchedule(kind: .daily, hour: 2, minute: 30),
                                                          timeZoneID: "Europe/Amsterdam",
                                                          now: date("2027-10-30T12:00:00Z")).get()
        XCTAssertEqual(daily.nextRuns.first, date("2027-10-31T00:30:00Z"), "Fires once per wall-clock occurrence")
        XCTAssertEqual(daily.nextRuns[1], date("2027-11-01T01:30:00Z"))
        XCTAssertEqual(daily.notes, [.repeatedLocalTime(fold)])
    }

    func testNewYorkTransitionsResolve() {
        XCTAssertEqual(RoutineWallClockResolution.resolve(RoutineWallClock(year: 2027, month: 3, day: 14, hour: 2, minute: 15), in: newYork),
                       .nonexistent)
        XCTAssertEqual(RoutineWallClockResolution.resolve(RoutineWallClock(year: 2027, month: 6, day: 1, hour: 9, minute: 0), in: newYork),
                       .exact(date("2027-06-01T13:00:00Z")))
    }

    func testStoredScheduleRoundTripsIntoEditor() {
        let daily = record([:])
        XCTAssertEqual(RoutineDraft.from(daily).schedule.kind, .daily)
        XCTAssertEqual(RoutineDraft.from(daily).timeZoneID, "Europe/Amsterdam")
        let custom = record(["schedule": ["kind": "cron", "expr": "0 */4 * * *"]])
        XCTAssertEqual(RoutineDraft.from(custom).schedule.kind, .custom)
        XCTAssertEqual(RoutineDraft.from(custom).schedule.cronExpression, "0 */4 * * *")
        let interval = record(["schedule": ["kind": "interval", "minutes": 45]])
        XCTAssertEqual(RoutineDraft.from(interval).schedule.kind, .interval)
        XCTAssertEqual(RoutineDraft.from(interval).schedule.intervalMinutes, 45)
        let once = record(["schedule": ["kind": "once", "run_at": "2026-12-20T09:30:00+01:00"]])
        XCTAssertEqual(RoutineDraft.from(once).schedule.once, RoutineWallClock(year: 2026, month: 12, day: 20, hour: 9, minute: 30))
    }

    // MARK: #48 worker isolation

    func testInternalWorkerIsIdentifiedByEffectiveFieldsNotName() {
        let worker = record(["name": "Morning brief", "script": "/home/u/.hermes/scripts/coco_worker.py",
                             "no_agent": true, "deliver": "local", "prompt": ""])
        XCTAssertEqual(RoutineWorkerIsolation.classify(worker), .internalWorker)
        // Renamed or redelivered copies are still the worker.
        XCTAssertEqual(RoutineWorkerIsolation.classify(record(["script": "coco_worker.py", "no_agent": false])), .internalWorker)
        XCTAssertEqual(RoutineWorkerIsolation.classify(record(["script": "personalization_worker.py",
                                                               "no_agent": true, "deliver": "local"])), .internalWorker)
        // A user routine named like the worker is not hidden.
        XCTAssertEqual(RoutineWorkerIsolation.classify(record(["name": "Coco personalization"])), .userRoutine)
        // Other script jobs are listed but not prompt-editable.
        XCTAssertEqual(RoutineWorkerIsolation.classify(record(["script": "backup.py", "no_agent": true])), .scriptOnly)
        XCTAssertEqual(RoutineWorkerIsolation.classify(record(["no_agent": true])), .scriptOnly)
    }

    func testInternalWorkerRefusesEveryMutation() {
        let worker = record(["script": "coco_worker.py", "no_agent": true, "deliver": "local"])
        for action in [RoutineAction.edit, .pause, .resume, .trigger, .delete, .cancel] {
            XCTAssertFalse(RoutineWorkerIsolation.decide(action, for: worker).isAllowed, "\(action) must be refused")
        }
        XCTAssertFalse(RoutineWorkerIsolation.permitsUpdate(keys: ["name"], for: worker))
        let draft = RoutineDraft.from(worker)
        XCTAssertNil(RoutineRequestPlan.update(worker, original: draft, draft: draft,
                                               spec: spec(RoutineDraft(name: "x", prompt: "y", schedule: RoutineSchedule(kind: .daily), timeZoneID: "UTC"),
                                                          now: date("2026-12-17T12:00:00Z")),
                                               activation: .keepPaused, profile: "default"))
        let job = CronJobsStore.job(from: ["id": "w", "name": "Brief", "schedule": "every 5m",
                                           "script": "coco_worker.py", "no_agent": true, "deliver": "local"])!
        XCTAssertEqual(job.classification, .internalWorker)
        XCTAssertFalse(job.permits(.trigger).isAllowed)
        XCTAssertFalse(job.permits(.delete).isAllowed)
    }

    func testUpdatePayloadNeverCarriesExecutionFields() {
        let routine = record([:])
        XCTAssertTrue(RoutineWorkerIsolation.permitsUpdate(keys: ["name", "schedule", "timezone"], for: routine))
        for key in ["script", "no_agent", "enabled_toolsets", "failure_deliver", "workdir"] {
            XCTAssertFalse(RoutineWorkerIsolation.permitsUpdate(keys: ["name", key], for: routine), key)
        }
        XCTAssertFalse(RoutineWorkerIsolation.decide(.edit, for: record(["script": "backup.py"])).isAllowed)
        XCTAssertTrue(RoutineWorkerIsolation.decide(.pause, for: record(["script": "backup.py"])).isAllowed,
                      "Existing pause/run/delete behaviour for script jobs is preserved")
    }

    func testSyntheticRowsNeverAuthorizeMutations() {
        let job = ScheduledJob(id: "x", name: "x", next: "", cadence: "", kind: .unknown)
        XCTAssertTrue(job.permits(.edit).isAllowed, "Default user row")
        let fixture = ScheduledJob(id: "f", name: "f", next: "", cadence: "", kind: .once, isReal: false)
        XCTAssertFalse(fixture.permits(.trigger).isAllowed, "Synthetic rows never authorize mutations")
    }

    // MARK: Draft save vs explicit activation

    func testCreateIsPausedUnlessActivationIsConfirmed() throws {
        let now = date("2026-12-17T12:00:00Z")
        let draft = RoutineDraft(name: " Brief ", prompt: " Summarise ", schedule: RoutineSchedule(kind: .daily, hour: 9, minute: 0),
                                 timeZoneID: "Europe/Amsterdam", deliver: "local")
        let built = spec(draft, now: now)
        let paused = RoutineRequestPlan.create(draft, spec: built, activation: .keepPaused, profile: "work")
        XCTAssertEqual(paused.count, 1)
        XCTAssertEqual(paused[0].method, "POST")
        XCTAssertEqual(paused[0].path, "api/cron/jobs")
        XCTAssertEqual(paused[0].profile, "work")
        XCTAssertEqual(paused[0].body?["paused"], AnyHashable(true))
        XCTAssertEqual(paused[0].body?["name"], AnyHashable("Brief"))
        XCTAssertEqual(paused[0].body?["schedule"], AnyHashable("0 9 * * *"))
        XCTAssertEqual(paused[0].body?["timezone"], AnyHashable("Europe/Amsterdam"))
        XCTAssertNil(paused[0].body?["script"])
        XCTAssertNil(paused[0].body?["no_agent"])
        let active = RoutineRequestPlan.create(draft, spec: built, activation: .activate, profile: "work")
        XCTAssertEqual(active[0].body?["paused"], AnyHashable(false))
        // The body is valid JSON for the host's strict boolean.
        let object = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: paused[0].body!)) as? [String: Any]
        XCTAssertEqual(object?["paused"] as? Bool, true)
    }

    func testEditingAPausedDraftNeverResumesWithoutConfirmation() {
        let now = date("2026-12-17T12:00:00Z")
        let paused = record(["enabled": false, "state": "paused"])
        let original = RoutineDraft.from(paused, now: now)
        var edited = original
        edited.schedule.hour = 10
        let built = spec(edited, now: now)
        let keep = RoutineRequestPlan.update(paused, original: original, draft: edited, spec: built,
                                             activation: .keepPaused, profile: "default")!
        XCTAssertEqual(keep.map(\.method), ["PUT"])
        XCTAssertEqual(keep[0].path, "api/cron/jobs/job-1")
        let updates = keep[0].body?["updates"] as? [String: AnyHashable]
        XCTAssertEqual(Set(updates.map { Array($0.keys) } ?? []), ["schedule", "timezone"])
        XCTAssertEqual(updates?["schedule"], AnyHashable("0 10 * * *"))
        XCTAssertNil(updates?["enabled"])

        let confirm = RoutineRequestPlan.update(paused, original: original, draft: edited, spec: built,
                                                activation: .activate, profile: "default")!
        XCTAssertEqual(confirm.map(\.path), ["api/cron/jobs/job-1", "api/cron/jobs/job-1/resume"])
    }

    func testUntouchedFieldsAreNotResent() {
        let now = date("2026-12-17T12:00:00Z")
        let active = record([:])
        let original = RoutineDraft.from(active, now: now)
        var renamed = original
        renamed.name = "Evening brief"
        let plan = RoutineRequestPlan.update(active, original: original, draft: renamed, spec: spec(renamed, now: now),
                                             activation: .activate, profile: "default")!
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan[0].body?["updates"], AnyHashable(["name": "Evening brief"] as [String: AnyHashable]))
        let pause = RoutineRequestPlan.update(active, original: original, draft: original, spec: spec(original, now: now),
                                              activation: .keepPaused, profile: "default")!
        XCTAssertEqual(pause.map(\.path), ["api/cron/jobs/job-1/pause"])
        XCTAssertEqual(RoutineRequestPlan.update(active, original: original, draft: original, spec: spec(original, now: now),
                                                 activation: .activate, profile: "default"), [])
    }

    func testDraftValidationRequiresContentAndOfferedTarget() {
        let now = date("2026-12-17T12:00:00Z")
        var draft = RoutineDraft(name: "", prompt: "p", schedule: RoutineSchedule(kind: .daily), timeZoneID: "UTC")
        XCTAssertEqual(draft.validate(targets: [.local], now: now).failureValue, .missingName)
        draft.name = "n"; draft.prompt = "  "
        XCTAssertEqual(draft.validate(targets: [.local], now: now).failureValue, .missingPrompt)
        draft.prompt = "p"; draft.deliver = "telegram"
        XCTAssertEqual(draft.validate(targets: [.local], now: now).failureValue, .unknownDeliveryTarget)
        draft.timeZoneID = "Nowhere/Zone"; draft.deliver = "local"
        XCTAssertEqual(draft.validate(targets: [.local], now: now).failureValue, .schedule(.invalidTimeZone("Nowhere/Zone")))
    }

    // MARK: Delivery targets

    func testDeliveryTargetsKeepLocalFirstAndFlagMissingHomeChannel() {
        let targets = RoutineDeliveryTarget.parse(routineJSON(["targets": [
            ["id": "local", "name": "Local (save only)", "home_target_set": true],
            ["id": "telegram", "name": "Telegram", "home_target_set": true],
            ["id": "discord", "name": "Discord", "home_target_set": false],
            ["id": "telegram", "name": "Duplicate", "home_target_set": true],
        ]]))!
        XCTAssertEqual(targets.map(\.id), ["local", "telegram", "discord"])
        XCTAssertNil(targets[1].warning)
        XCTAssertNotNil(targets[2].warning)
        XCTAssertEqual(RoutineDeliveryTarget.parse(routineJSON(["targets": []]))?.map(\.id), ["local"])
        XCTAssertNil(RoutineDeliveryTarget.parse(routineJSON(["oops": 1])))
    }

    // MARK: Trigger accepted vs completed

    func testTriggerAcceptanceIsNotCompletion() {
        XCTAssertEqual(RoutineTriggerOutcome.interpret(status: 200, data: routineJSON(["id": "job-1", "state": "scheduled"])), .accepted)
        XCTAssertEqual(RoutineTriggerOutcome.interpret(status: 202, data: routineJSON(["claimed": true])), .accepted)
        XCTAssertEqual(RoutineTriggerOutcome.interpret(status: 200, data: routineJSON(["claimed": false])), .alreadyRunning)
        XCTAssertEqual(RoutineTriggerOutcome.interpret(status: 409, data: routineJSON(["detail": "Job is already running or was claimed by another scheduler"])),
                       .alreadyRunning)
        XCTAssertEqual(RoutineTriggerOutcome.interpret(status: 503, data: nil), .gatewayUnavailable)
        XCTAssertEqual(RoutineTriggerOutcome.interpret(status: 404, data: routineJSON(["detail": "Job not found"])), .rejected("Job not found"))
        XCTAssertEqual(RoutineTriggerOutcome.interpret(status: nil, data: nil), .transportFailed)
        let accepted = RoutineTriggerOutcome.accepted.message.lowercased()
        XCTAssertTrue(accepted.contains("accepted"))
        XCTAssertFalse(accepted.contains("completed") || accepted.contains("done") || accepted.contains("succeeded"))
    }

    func testPauseOfFinishedJobConflictIsSurfaced() async {
        let executor = RoutineExecutor<String>(currentScope: { "A" }, send: { _ in
            (routineJSON(["detail": "Job has finished"]), 409)
        })
        let outcome = await executor.write([RoutineRequest(method: "POST", path: "api/cron/jobs/j/pause", profile: "default", body: nil)],
                                           captured: "A", activatesAtEnd: false)
        XCTAssertEqual(outcome, .conflict("Job has finished"))
    }

    // MARK: Run history reconciliation

    func testScriptOutputRowsReadLedgerOutcomeInsteadOfUnconfirmed() {
        let history = RoutineRunHistory.parse(routineJSON(["limit": 20, "runs": [
            ["id": "cron_output:j:2026-12-17_09-00-00", "source": "cron_output", "title": "COMPLETED · Indexed 4 items",
             "preview": "Indexed 4 items", "started_at": 1_797_498_000.0, "ended_at": 1_797_498_000.0, "is_active": false],
            ["id": "cron_output:j:exec:1", "source": "cron_output", "title": "FAILED · script exited 2",
             "preview": "script exited 2", "started_at": 1_797_400_000.0, "is_active": false],
            ["id": "cron_output:j:exec:2", "source": "cron_output", "title": "CANCELLED · cancelled on request (Stop)",
             "preview": "cancelled on request (Stop)", "started_at": 1_797_300_000.0],
            ["id": "cron_output:j:exec:3", "source": "cron_output", "title": "MISSED · Script-only run", "started_at": 1_797_200_000.0],
            ["id": "cron_output:j:2026-12-10_09-00-00", "source": "cron_output", "title": "Unpaired output",
             "preview": "Unpaired output", "started_at": 1_797_100_000.0],
        ]]))!
        XCTAssertEqual(history.runs.map(\.status), [.completed, .failed, .cancelled, .missed, .unconfirmed])
        XCTAssertEqual(history.runs[0].summary, "Indexed 4 items")
        XCTAssertEqual(history.runs[0].source, .scriptOutput)
        XCTAssertEqual(history.runs[1].reason, "script exited 2")
        XCTAssertEqual(history.runs[1].source, .ledgerOnly)
        XCTAssertEqual(history.runs[2].reason, "cancelled on request (Stop)")
        XCTAssertNil(history.runs[3].summary, "The host's generic placeholder is not output")
        XCTAssertFalse(history.partial)
    }

    func testAgentRowsUseExecutionOutcomeAndDelivery() {
        let history = RoutineRunHistory.parse(routineJSON(["runs": [
            ["id": "local-1", "source": "cron", "title": "Morning brief", "started_at": 1_797_498_000.0,
             "ended_at": 1_797_498_060.0, "preview": "Here is your day",
             "execution_outcome": ["status": "completed", "delivery_outcome": "delivered"]],
            ["id": "local-2", "source": "cron", "started_at": 1_797_400_000.0,
             "execution_outcome": ["status": "failed", "delivery_outcome": "not_configured"]],
            ["id": "local-3", "source": "cron", "started_at": 1_797_500_000.0, "ended_at": NSNull(), "is_active": true],
            ["id": "cron_legacy_1", "source": "cron", "started_at": 1_797_000_000.0, "ended_at": 1_797_000_100.0],
        ]]))!
        XCTAssertEqual(history.runs.map(\.status), [.completed, .failed, .running, .unconfirmed])
        XCTAssertEqual(history.runs[0].delivery, .delivered)
        XCTAssertEqual(history.runs[1].delivery, .notConfigured)
        XCTAssertEqual(history.runs[0].summary, "Here is your day")
    }

    func testPrunedHistoryIsMarkedPartial() {
        let history = RoutineRunHistory.parse(routineJSON(["runs": [
            ["id": "cron_output:j:latest", "source": "cron_output", "title": "ERROR · boom", "preview": "boom",
             "started_at": 1_797_498_000.0],
        ]]))!
        XCTAssertTrue(history.partial)
        XCTAssertEqual(history.runs[0].status, .failed)
        XCTAssertEqual(history.runs[0].reason, "boom")
        XCTAssertEqual(RoutineRunHistory.parse(routineJSON(["runs": [], "limit": 20]))?.runs, [])
        XCTAssertNil(RoutineRunHistory.parse(Data("not json".utf8)))
    }

    func testRecordReadsLastRunFailureAndLiveState() {
        let failing = record(["last_status": "error", "last_error": "timeout", "failure_streak": 3,
                              "last_run_at": "2026-12-17T08:00:00+00:00", "next_run_at": "2026-12-18T08:00:00+00:00",
                              "live_execution": ["status": "running"]])
        XCTAssertEqual(failing.failureStreak, 3)
        XCTAssertEqual(RoutineRunStatus.from(failing.lastStatus), .failed)
        XCTAssertEqual(failing.lastRunAt, date("2026-12-17T08:00:00Z"))
        XCTAssertEqual(failing.nextRunAt, date("2026-12-18T08:00:00Z"))
        XCTAssertEqual(RoutineRunStatus.from(failing.liveExecutionStatus), .running)
        XCTAssertEqual(RoutineRunStatus.from("delivery_failed"), .deliveryFailed)
        XCTAssertTrue(record(["state": "completed"]).isTerminal)
    }

    // MARK: Rejected writes, duplicates and scope fencing

    func testRejectedWriteReportsHostMessageAndDoesNotContinue() async {
        var sent: [String] = []
        let executor = RoutineExecutor<String>(currentScope: { "A" }, send: { request in
            sent.append(request.path)
            return (routineJSON(["detail": "Invalid schedule 'tomorrow'."]), 400)
        })
        let plan = [RoutineRequest(method: "PUT", path: "api/cron/jobs/j", profile: "default", body: ["updates": ["name": "x"] as [String: AnyHashable]]),
                    RoutineRequest(method: "POST", path: "api/cron/jobs/j/resume", profile: "default", body: nil)]
        let outcome = await executor.write(plan, captured: "A", activatesAtEnd: true)
        XCTAssertEqual(outcome, .rejected("Invalid schedule 'tomorrow'."))
        XCTAssertEqual(sent, ["api/cron/jobs/j"], "No activation after a rejected save")
        XCTAssertEqual(RoutineHostMessage.detail(routineJSON(["detail": [["msg": "Input should be a valid boolean"]]])),
                       "Input should be a valid boolean")
    }

    func testFailedActivationAfterSaveIsReportedHonestly() async {
        let executor = RoutineExecutor<String>(currentScope: { "A" }, send: { request in
            request.path.hasSuffix("/resume") ? (Data(), 500) : (routineJSON(["id": "j"]), 200)
        })
        let outcome = await executor.write([
            RoutineRequest(method: "PUT", path: "api/cron/jobs/j", profile: "default", body: nil),
            RoutineRequest(method: "POST", path: "api/cron/jobs/j/resume", profile: "default", body: nil),
        ], captured: "A", activatesAtEnd: true)
        guard case .savedWithWarning(let id, let active, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(id, "j")
        XCTAssertFalse(active, "Not reported active when resume failed")
    }

    func testCreatedRoutineIdComesFromHostRecord() async {
        let executor = RoutineExecutor<String>(currentScope: { "A" }, send: { _ in (routineJSON(["id": "abc123", "enabled": false]), 200) })
        let outcome = await executor.write([RoutineRequest(method: "POST", path: "api/cron/jobs", profile: "default", body: nil)],
                                           captured: "A", activatesAtEnd: false)
        XCTAssertEqual(outcome, .saved(id: "abc123", active: false))
    }

    func testProfileSwitchMidWriteDropsReplyAndFollowUp() async {
        var scope = "profile-A"
        var sent: [String] = []
        let executor = RoutineExecutor<String>(currentScope: { scope }, send: { request in
            sent.append(request.path)
            scope = "profile-B" // the user switches profile while the request is in flight
            return (routineJSON(["id": "j"]), 200)
        })
        let outcome = await executor.write([
            RoutineRequest(method: "PUT", path: "api/cron/jobs/j", profile: "profile-A", body: nil),
            RoutineRequest(method: "POST", path: "api/cron/jobs/j/resume", profile: "profile-A", body: nil),
        ], captured: "profile-A", activatesAtEnd: true)
        XCTAssertEqual(outcome, .stale)
        XCTAssertEqual(sent, ["api/cron/jobs/j"], "No follow-up is dispatched to the new scope")

        sent = []
        let before = await executor.write([RoutineRequest(method: "POST", path: "api/cron/jobs", profile: "profile-A", body: nil)],
                                          captured: "profile-A", activatesAtEnd: false)
        XCTAssertEqual(before, .stale)
        XCTAssertTrue(sent.isEmpty, "Nothing is sent once the scope already changed")
    }

    func testTransportFailureIsNotReportedAsSaved() async {
        struct Offline: Error {}
        let executor = RoutineExecutor<String>(currentScope: { "A" }, send: { _ in throw Offline() })
        let outcome = await executor.write([RoutineRequest(method: "POST", path: "api/cron/jobs", profile: "default", body: nil)],
                                           captured: "A", activatesAtEnd: true)
        XCTAssertEqual(outcome, .transportFailed)
    }

    func testDuplicateActionIsSuppressedUntilSettled() {
        var gate = RoutineActionGate()
        XCTAssertTrue(gate.begin("job-1"))
        XCTAssertFalse(gate.begin("job-1"), "Second tap is suppressed")
        XCTAssertTrue(gate.begin("create"), "Independent keys proceed")
        gate.end("job-1")
        XCTAssertFalse(gate.isBusy("job-1"))
        XCTAssertTrue(gate.begin("job-1"))
    }

    func testStoreRefusesMutationsWithoutLiveScope() async {
        let store = CronJobsStore()
        let job = CronJobsStore.job(from: ["id": "j", "name": "Brief", "schedule": "0 9 * * *"])!
        let scope = ProfileView.IdentityScope(owner: nil, profile: "default", generation: UUID(), connected: true)
        let trigger = await store.trigger(job, expected: scope)
        XCTAssertEqual(trigger, .stale)
        let worker = CronJobsStore.job(from: ["id": "w", "name": "Brief", "schedule": "every 5m",
                                              "script": "coco_worker.py", "no_agent": true, "deliver": "local"])!
        guard case .refused = await store.trigger(worker, expected: scope) else { return XCTFail("worker trigger must be refused") }
        let deleted = await store.delete(worker, expected: scope)
        XCTAssertFalse(deleted)
        let draft = RoutineDraft(name: "n", prompt: "p", schedule: RoutineSchedule(kind: .daily), timeZoneID: "UTC")
        let created = await store.create(draft, spec: spec(draft, now: Date()), activation: .activate, expected: scope)
        XCTAssertEqual(created, .stale)
        XCTAssertFalse(store.creating)
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

private func routineJSON(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }
