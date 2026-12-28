import Foundation
import CoreGraphics
import SwiftUI
import Testing
@testable import Hermes

@MainActor
@Suite("Activity artwork")
struct CocoActivityArtworkRegressionTests {
    private func entry(name: String, args: [String: Any]?,
                       verdict: ActivityWork.Verdict = .succeeded,
                       wire: Bool = true) -> ProfileActivity {
        let operation = ActivityWork.operation(name: name, args: args)
        var work = ActivityWork()
        work.reduce(.start)
        work.reduce(.callStarted("call", operation.label, operation: operation))
        work.reduce(.callFinished("call", operation.label,
                                  .init(verdict: verdict, exitCode: nil, processID: nil),
                                  wire: wire, operation: operation))
        work.reduce(.ending(.complete, userRow: nil))
        var activity = ProfileActivity(title: "Fixture", summary: "")
        work.project(&activity)
        activity.work = work
        return activity
    }

    @Test("Current and legacy Hermes operations select the appropriate artwork")
    func operationIcons() {
        #expect(ActivityArtwork.settledKind(for: entry(name: "terminal", args: ["command": "pwd"])) == .task)
        #expect(ActivityArtwork.settledKind(for: entry(name: "web_search", args: ["query": "weather"])) == .web)
        #expect(ActivityArtwork.settledKind(for: entry(name: "mcp__gmail__send_email", args: [:])) == .mail)
        #expect(ActivityArtwork.settledKind(for: entry(name: "mcp__icloud_mail__mail_send", args: [:])) == .mail)
        #expect(ActivityArtwork.settledKind(for: entry(name: "cronjob_manage", args: ["action": "create", "schedule": "in 30m"])) == .reminder)
        #expect(ActivityArtwork.settledKind(for: entry(name: "cronjob_manage", args: ["action": "create", "schedule": "2027-01-01T09:00:00"])) == .reminder)
        #expect(ActivityArtwork.settledKind(for: entry(name: "cronjob_manage", args: ["action": "create", "schedule": "every 2h"])) == .routine)
        #expect(ActivityArtwork.settledKind(for: entry(name: "cronjob_manage", args: ["action": "create", "schedule": "0 9 * * *"])) == .routine)
        #expect(ActivityArtwork.settledKind(for: entry(name: "cronjob_manage", args: ["action": "create", "schedule": "30m", "repeat": 1])) == .reminder)
        #expect(ActivityArtwork.settledKind(for: entry(name: "cronjob", args: ["action": "create", "schedule": ["kind": "once"]])) == .reminder)
    }

    @Test("Single deferred calls recover their actual tool identity")
    func wrappedTools() {
        let mail: [String: Any] = ["name": "mcp__gmail__send_email", "arguments": [:] as [String: Any]]
        let cron: [String: Any] = ["name": "cronjob_manage", "arguments": ["action": "create", "schedule": "in 30m"]]
        let web: [String: Any] = ["name": "web_search", "arguments": ["query": "test"]]
        #expect(ActivityArtwork.settledKind(for: entry(name: "tool_call", args: ["calls": [mail]])) == .mail)
        #expect(ActivityArtwork.settledKind(for: entry(name: "tool_call", args: ["calls": [cron]])) == .reminder)
        #expect(ActivityArtwork.settledKind(for: entry(name: "tool_call", args: ["calls": [web]])) == .web)
        #expect(ActivityArtwork.settledKind(for: entry(name: "tool_call", args: ["calls": [mail, cron]])) == .task)
    }

    @Test("Unknown, failed, and nonsend operations do not show a success-marked icon")
    func unknownOrFailed() {
        #expect(ActivityArtwork.settledKind(for: entry(name: "mcp__gmail__send_email", args: nil, verdict: .failed)) == .task)
        #expect(ActivityArtwork.settledKind(for: entry(name: "mcp__gmail__send_email", args: nil, verdict: .unknown)) == .task)
        #expect(ActivityArtwork.settledKind(for: entry(name: "mcp__gmail__create_draft", args: nil)) == .task)
        #expect(ActivityArtwork.settledKind(for: entry(name: "cronjob_manage", args: ["action": "list"])) == .task)
        #expect(ActivityArtwork.settledKind(for: entry(name: "mcp__other__send_email", args: nil)) == .task)
    }

    @Test("Exact-ID history repairs an existing record without changing its result")
    func historyRepair() {
        var work = ActivityWork()
        work.reduce(.start)
        work.reduce(.callStarted("mail", "Using a connected app"))
        work.reduce(.callFinished("mail", "Using a connected app",
                                  .init(verdict: .succeeded, exitCode: nil, processID: nil), wire: true))
        work.reduce(.ending(.complete, userRow: nil))
        let operation = ActivityWork.operation(name: "tool_call", args: [
            "calls": [["name": "mcp__gmail__send_email", "arguments": [:] as [String: Any]]]
        ])
        work.reduce(.callStarted("mail", operation.label, operation: operation))
        #expect(work.calls.first?.wireVerdict == true)
        #expect(work.calls.first?.result?.verdict == .succeeded)
        var activity = ProfileActivity(title: "Fixture", summary: "")
        work.project(&activity)
        activity.work = work
        #expect(ActivityArtwork.settledKind(for: activity) == .mail)
        #expect(ActivityArtwork.settledKind(for: entry(name: "mcp__gmail__send_email", args: [:], wire: false)) == .mail)
    }

    @Test("Task tile is symmetric around the center of the artwork canvas")
    func centeredGrid() {
        let tiles = ActivityArtwork.taskTileRects
        #expect(tiles.count == 4)
        #expect(tiles.allSatisfy { $0.width == $0.height })
        let bounds = tiles.reduce(CGRect.null) { $0.union($1) }
        #expect(bounds.midX == 22)
        #expect(bounds.midY == 22)
        #expect(bounds.width == bounds.height)
    }
}


@MainActor
@Suite("Schedule presentation")
struct CocoSchedulePresentationTests {
    @Test("Only supported host schedule shapes choose specific artwork")
    func categories() {
        #expect(JobKind.classify(["kind": "interval"]) == .interval)
        #expect(JobKind.classify(["kind": "once"]) == .once)
        #expect(JobKind.classify("in 30m") == .once)
        #expect(JobKind.classify("every 4h") == .interval)
        #expect(JobKind.classify("*/15 * * * *") == .interval)
        #expect(JobKind.classify("0 */4 * * *") == .interval)
        #expect(JobKind.classify("0 9 * * *") == .calendar)
        #expect(JobKind.classify("0 9 1 * *") == .calendar)
        #expect(JobKind.classify("*/15 8-21 * * 1-5") == .calendar)
        #expect(JobKind.classify(["kind": "cron", "expr": "0 9 * * 1"]) == .calendar)
        #expect(JobKind.classify("unknown") == .unknown)
        #expect(JobKind.classify(nil) == .unknown)
    }

    @Test("Sections sort by actual next run, then name and ID, not formatted text")
    func sections() {
        let later = ScheduledJob(id: "c", name: "A", next: "9am", cadence: "", kind: .calendar, nextRunAt: Date(timeIntervalSince1970: 200))
        let early = ScheduledJob(id: "b", name: "B", next: "10am", cadence: "", kind: .interval, nextRunAt: Date(timeIntervalSince1970: 100))
        let unknown = ScheduledJob(id: "a", name: "A", next: "—", cadence: "", kind: .unknown)
        var paused = early
        paused.enabled = false
        #expect(ScheduledJob.ordered([later, unknown, early], enabled: true).map(\.id) == ["b", "c", "a"])
        #expect(ScheduledJob.ordered([later, paused, unknown], enabled: false).map(\.id) == ["b"])
    }

    @Test("Monthly expression is not mislabeled as daily, and nonwhole hours remain precise")
    func cadence() {
        #expect(CronJobsStore.job(from: ["id": "1", "schedule": "0 9 1 * *"])?.cadence == "0 9 1 * *")
        #expect(CronJobsStore.job(from: ["id": "2", "schedule": ["kind": "interval", "minutes": 90]])?.cadence == "Every 90 minutes")
        #expect(CronJobsStore.job(from: ["id": "3", "schedule": ["kind": "interval", "seconds": 30]])?.cadence == "Every 30 seconds")
    }

    @Test("Reveal keeps the original maximum stagger and 300ms fade")
    func revealTiming() {
        var clock = RevealClock()
        clock.sync(text: "one two three", now: 10)
        #expect(abs(clock.starts[4] - clock.starts[0] - 0.018) < 0.00001)
        #expect(RevealClock.fade == 0.3)
    }
}


@MainActor
@Suite("Receipt-backed activity and approval artwork")
struct ReceiptArtworkTests {
    private func activity(_ tool: String, result: [String: Any], arguments: [String: Any] = [:],
                          error: Bool = false) -> ProfileActivity {
        let op = ActivityWork.operation(name: tool, args: arguments)
        var work = ActivityWork()
        work.reduce(.start)
        work.reduce(.callStarted("call", op.label, operation: op))
        let receipt = ActivityWork.Result.decode(["name": tool, "result": result, "is_error": error])
        work.reduce(.callFinished("call", op.label, receipt, wire: true, operation: op))
        work.reduce(.ending(.complete, userRow: nil))
        var record = ProfileActivity(title: "Fixture", summary: "")
        work.project(&record)
        record.work = work
        return record
    }

    @Test("Verified writes and concrete patch receipts select artifact artwork")
    func artifactReceipts() {
        #expect(ActivityArtwork.settledKind(for: activity("write_file", result: ["verified": true, "bytes_written": 42])) == .artifact)
        #expect(ActivityArtwork.settledKind(for: activity("patch", result: ["success": true, "files_created": ["example.txt"]])) == .artifact)
        #expect(ActivityArtwork.settledKind(for: activity("patch", result: ["success": true, "files_modified": ["example.txt"]])) == .artifact)
        #expect(ActivityArtwork.settledKind(for: activity("patch", result: ["success": true, "no_change": true])) == .task)
        #expect(ActivityArtwork.settledKind(for: activity("patch", result: ["success": true, "files_deleted": ["example.txt"]])) == .task)
        #expect(ActivityArtwork.settledKind(for: activity("write_file", result: ["verified": false, "bytes_written": 42])) == .task)
        #expect(ActivityArtwork.settledKind(for: activity("read_file", result: ["verified": true, "bytes_written": 42])) == .task)
        #expect(ActivityArtwork.settledKind(for: activity("patch", result: ["success": true, "files_modified": ["example.txt"]], error: true)) == .task)
        #expect(ActivityArtwork.settledKind(for: activity("mcp__unknown__patch", result: ["success": true, "files_modified": ["example.txt"]])) == .task)
    }

    @Test("Legacy/opt-in send events require an actual delivery receipt")
    func messageReceipts() {
        #expect(ActivityArtwork.settledKind(for: activity("send_message", result: ["success": true, "message_id": "id"])) == .message)
        #expect(ActivityArtwork.settledKind(for: activity("send_message", result: ["success": true, "media_delivered": true])) == .message)
        #expect(ActivityArtwork.settledKind(for: activity("send_message", result: ["success": true, "skipped": true, "message_id": "id"])) == .task)
        #expect(ActivityArtwork.settledKind(for: activity("send_message", result: ["success": true])) == .task)
        #expect(ActivityArtwork.settledKind(for: activity("send_message", result: ["success": true, "message_id": "id"], arguments: ["action": "list"])) == .task)
        #expect(ActivityArtwork.settledKind(for: activity("message_agent", result: ["success": true, "message_id": "id"])) == .task)
    }

    @Test("Old records remain decodable and new receipts preserve only the category")
    func receiptPersistence() throws {
        let old = try JSONDecoder().decode(ActivityWork.Result.self, from: Data(#"{"verdict":"succeeded"}"#.utf8))
        #expect(old.confirmedArtwork == nil)
        let result = ActivityWork.Result.decode(["name": "patch", "result": ["success": true, "files_modified": ["/private/secret.txt"]]])
        let data = try JSONEncoder().encode(result)
        #expect(!String(decoding: data, as: UTF8.self).contains("secret.txt"))
        #expect(try JSONDecoder().decode(ActivityWork.Result.self, from: data).confirmedArtwork == .artifact)
    }

    @Test("Approval artwork uses explicit metadata rather than request text")
    func approvalFallbacks() {
        #expect(PermissionTarget.from(params: ["kind": "network", "host": "example.org"])?.fallbackArtwork == .network)
        #expect(PermissionTarget.from(params: ["website": "https://example.org"])?.fallbackArtwork == .web)
        #expect(PermissionTarget.from(params: ["kind": "connector", "service": "other"])?.fallbackArtwork == .connector)
        #expect(PermissionTarget.from(params: ["kind": "command", "host": "example.org"])?.fallbackArtwork == .command)
        #expect(PermissionTarget.from(params: ["kind": "access", "path": "/tmp/report.txt"])?.fallbackArtwork == .file)
        #expect(PermissionTarget.from(params: ["service": "outlook_email"])?.brand == "outlook")
        #expect(PermissionTarget.from(params: ["website": "https://outlook.live.com"])?.brand == "outlook")
        #expect(PermissionTarget.from(params: ["website": "https://outlook.live.com.example.org"])?.brand == nil)
        #expect(PermissionTarget.from(params: ["description": "Send an Outlook email"]) == nil)
    }
}


@MainActor
@Suite("Status and Activity detail")
struct StatusDetailTests {
    @Test("Actionable, cleared and compaction statuses bypass the paint queue")
    func urgentPresentation() {
        #expect(StatusPillPresentation.transitionDuration == 0.20)
        #expect(!StatusPillPresentation.shouldSnap(from: "Reading file", to: "Searching files", reduceMotion: false))
        #expect(StatusPillPresentation.shouldSnap(from: "Reading file", to: "Waiting for your answer", reduceMotion: false))
        #expect(StatusPillPresentation.shouldSnap(from: "Waiting for your answer", to: "Reading file", reduceMotion: false))
        #expect(StatusPillPresentation.shouldSnap(from: "Thinking", to: "Stopping", reduceMotion: false))
        #expect(StatusPillPresentation.shouldSnap(from: "Thinking", to: "", reduceMotion: false))
        #expect(StatusPillPresentation.shouldSnap(from: "Thinking", to: LiveStatus.collectingThoughts, reduceMotion: false))
        #expect(StatusPillPresentation.shouldSnap(from: LiveStatus.collectingThoughts, to: "Thinking", reduceMotion: false))
        #expect(StatusPillPresentation.shouldSnap(from: "Reading file", to: "Thinking", reduceMotion: true))
    }

    @Test("Working glyph retains eight discrete poses and its original cycle")
    func glyphPoses() {
        #expect(WorkingDotsMotion.cycleDuration == 1.6)
        #expect(WorkingDotsMotion.sampleInterval == 0.1)
        #expect(WorkingDotsMotion.poses.count == 8)
        for index in 0..<8 {
            let midpoint = (Double(index) + 0.5) * 0.2
            #expect(WorkingDotsMotion.phase(at: midpoint) == index)
            #expect(WorkingDotsMotion.phase(at: midpoint + 1.6) == index)
        }
        #expect(WorkingDotsMotion.phase(at: -0.1) == 7)
        #expect(WorkingDotsMotion.phase(at: 0) == 0)
    }

    @Test("A complete turn with failed or unresolved steps is not a green clean completion")
    func badgeTruth() {
        let clean = ProfileActivity(title: "Fixture", summary: "")
        #expect(ActivityDetail.badgeLabel(clean) == "Complete")
        #expect(ActivityDetail.badgeTint(clean) == .green)
        var partial = clean
        partial.steps = [ProfileStep(title: "Check", detail: "Not confirmed", state: .pending),
                         ProfileStep(title: "Edit", detail: "Failed", state: .failed)]
        #expect(ActivityDetail.badgeLabel(partial) == "Complete")
        #expect(ActivityDetail.badgeTint(partial) == ProfileActivity.amber)
        #expect(ActivityDetail.completionQualifier(partial) == "1 step failed, 1 unconfirmed")
        partial.outcome = "Complete"
        #expect(ActivityDetail.badgeTint(partial) == ProfileActivity.amber)
        partial.outcome = "Failed"
        #expect(ActivityDetail.badgeLabel(partial) == "Failed")
        #expect(ActivityDetail.badgeTint(partial) == .red)
        #expect(ActivityDetail.completionQualifier(partial) == nil)
        partial.outcome = "Interrupted"
        #expect(ActivityDetail.badgeTint(partial) == .secondary)
    }

    @Test("Yesterday is explicit in detail but the list retains its time-only label")
    func detailDate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Amsterdam"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 12)))
        var item = ProfileActivity(title: "Fixture", summary: "")
        item.date = try #require(calendar.date(byAdding: .day, value: -1, to: now))
        let bare = ActivityDetail.timeStamp(for: item, includeDay: false, now: now, calendar: calendar)
        #expect(ActivityDetail.timeStamp(for: item, now: now, calendar: calendar) == "Yesterday at " + bare)
        item.date = now
        #expect(ActivityDetail.timeStamp(for: item, now: now, calendar: calendar) == bare)
        item.date = try #require(calendar.date(byAdding: .day, value: -2, to: now))
        #expect(!ActivityDetail.timeStamp(for: item, now: now, calendar: calendar).hasPrefix("Yesterday"))
    }
}


@MainActor
@Suite("Composer attachment presentation")
struct ComposerPresentationTests {
    @Test("The same draft predicate admits text and attachment-only sends")
    func sendable() {
        #expect(!ComposerDraftPolicy.hasContent(text: "", attachmentCount: 0))
        #expect(!ComposerDraftPolicy.hasContent(text: " \t\n", attachmentCount: 0))
        #expect(ComposerDraftPolicy.hasContent(text: " Hello ", attachmentCount: 0))
        #expect(ComposerDraftPolicy.hasContent(text: "", attachmentCount: 1))
        #expect(ComposerDraftPolicy.hasContent(text: " \n", attachmentCount: 1))
    }

    @Test("Composer media tiles keep their dimensions and native hit target")
    func tileMetrics() {
        #expect(ComposerAttachmentTileMetrics.side == 88)
        #expect(ComposerAttachmentTileMetrics.gap == 8)
        #expect(ComposerAttachmentTileMetrics.dismissGlyph == 24)
        #expect(ComposerAttachmentTileMetrics.hitTarget >= 44)
        #expect(ComposerAttachmentTileMetrics.thumbnailSide >= ComposerAttachmentTileMetrics.side * 3)
    }

    @Test("Unsent file previews have their own local identity, not an empty remote path")
    func previewIdentity() {
        let a = MessageAttachment(kind: .file, name: "same.pdf", path: "", content: nil, tokens: nil, isPaste: false)
        let b = MessageAttachment(kind: .file, name: "same.pdf", path: "", content: nil, tokens: nil, isPaste: false)
        let bytes = Data([1, 2, 3])
        let first = AttachmentViewer(attachment: a, scope: .local, localData: bytes)
        let second = AttachmentViewer(attachment: b, scope: .local, localData: bytes)
        #expect(first.previewKey != second.previewKey)
        #expect(first.previewKey.hasPrefix("draft:"))
        #expect(first.previewKey == AttachmentViewer(attachment: a, scope: .local, localData: bytes).previewKey)
    }
}


@MainActor
@Suite("Sidebar search")
struct SidebarSearchTests {
    @Test("Local filtering uses one whitespace policy")
    func normalizedQuery() {
        #expect(SidebarSearchPresentation.normalized(" \n\t ") == "")
        #expect(SidebarSearchPresentation.normalized("  Project Coco \n") == "Project Coco")
    }

    @Test("A pending or failed history refresh never masquerades as no matches")
    func emptySearch() {
        #expect(SidebarSearchPresentation.emptyText(query: "Coco", status: .loading) == "Loading chats…")
        #expect(SidebarSearchPresentation.emptyText(query: "Coco", status: .idle) == "Loading chats…")
        #expect(SidebarSearchPresentation.emptyText(query: "Coco", status: .failed("Offline")) == "Couldn't load chats. Offline")
        #expect(SidebarSearchPresentation.emptyText(query: "Coco", status: .loaded) == "No chats match")
        #expect(SidebarSearchPresentation.emptyText(query: " \n ", status: .loaded) == "No chats yet")
    }
}


@MainActor
@Suite("Identity card presentation")
struct IdentityPresentationTests {
    @Test("The two file cards share compact geometry and native touch size")
    func cardMetrics() {
        #expect(IdentityCardMetrics.height == 150)
        #expect(IdentityCardMetrics.gap == 14)
        #expect(IdentityCardMetrics.radius == 16)
        #expect(IdentityCardMetrics.editHeight == 36)
        #expect(IdentityCardMetrics.hitTarget >= 44)
        #expect(CocoContentTokens.inset == 16)
        #expect(CocoContentTokens.tight == 4)
    }

    @Test("Both mesh families retain nine colors and nine bounded control points")
    func meshGeometry() {
        for memory in [false, true] {
            #expect(IdentityPalette.random(memory: memory).colors.count == 9)
            #expect(IdentityMeshGeometry.points(at: 0, memory: memory) != IdentityMeshGeometry.points(at: 1, memory: memory))
            for seconds in stride(from: 0.0, through: 120.0, by: 0.25) {
                let p = IdentityMeshGeometry.points(at: seconds, memory: memory)
                #expect(p.count == 9)
                #expect(p[0] == SIMD2<Float>(0, 0))
                #expect(p[2] == SIMD2<Float>(1, 0))
                #expect(p[6] == SIMD2<Float>(0, 1))
                #expect(p[8] == SIMD2<Float>(1, 1))
                #expect(p[1].y == 0 && p[7].y == 1)
                #expect(p[3].x == 0 && p[5].x == 1)
                #expect(p.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) })
                #expect((0.3...0.7).contains(p[4].x) && (0.3...0.7).contains(p[4].y))
            }
            #expect(IdentityMeshGeometry.points(at: .nan, memory: memory) == IdentityMeshGeometry.points(at: 0, memory: memory))
        }
    }
}


@MainActor
@Suite("Randomized Identity palettes")
struct IdentityPaletteTests {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    @Test("Hue families, jitter and HSV ranges remain bounded")
    func paletteRanges() {
        #expect(IdentityPalette.hueFamilies(memory: false) == [0.08, 0.15, 0.02, 0.55, 0.8])
        #expect(IdentityPalette.hueFamilies(memory: true) == [0.02, 0.55, 0.75, 0.35, 0.15])
        for memory in [false, true] {
            var generator = Generator(state: 20261216)
            var seen = Set<Double>()
            for _ in 0..<256 {
                let palette = IdentityPalette.random(memory: memory, using: &generator)
                seen.insert(palette.baseHue)
                #expect(palette.stops.count == 9)
                #expect(palette.colors.count == 9)
                for stop in palette.stops {
                    #expect((0..<1).contains(stop.hue))
                    let distance = abs(stop.hue - palette.baseHue)
                    #expect(min(distance, 1 - distance) <= 0.050000001)
                    #expect((memory ? 0.60..<0.95 : 0.15..<0.45).contains(stop.saturation))
                    #expect((memory ? 0.25..<0.75 : 0.40..<0.70).contains(stop.brightness))
                }
            }
            #expect(seen == Set(IdentityPalette.hueFamilies(memory: memory)))
        }
    }

    @Test("Hue wraps across red and injectable randomness is reproducible")
    func wrappingAndRandomness() {
        #expect(abs(IdentityPalette.wrappedHue(-0.02) - 0.98) < 1e-10)
        #expect(abs(IdentityPalette.wrappedHue(1.02) - 0.02) < 1e-10)
        #expect(IdentityPalette.wrappedHue(1) == 0)
        var a = Generator(state: 42)
        var b = Generator(state: 42)
        let first = IdentityPalette.random(memory: true, using: &a)
        #expect(first == IdentityPalette.random(memory: true, using: &b))
        #expect(first != IdentityPalette.random(memory: true, using: &a))
    }
}


@MainActor
@Suite("Consolidated parity Identity authority")
struct CocoIdentityAuthorityTests {
    @Test("Missing Soul is a confirmed blank, not an unsuccessful read")
    func soulSnapshot() {
        typealias Snapshot = ProfileView.SoulSnapshot
        #expect(Snapshot.decode(Data(#"{"exists":false,"content":""}"#.utf8)) == Snapshot(text: "", exists: false))
        #expect(Snapshot.decode(Data(#"{"exists":true,"content":""}"#.utf8)) == Snapshot(text: "", exists: true))
        #expect(Snapshot.decode(Data(#"{"exists":true,"content":"Be helpful."}"#.utf8))?.text == "Be helpful.")
        #expect(Snapshot.decode(Data(#"{"content":""}"#.utf8)) == nil)
        #expect(Snapshot.decode(Data(#"{"exists":false,"content":"unexpected"}"#.utf8)) == nil)
        #expect(Snapshot.decode(Data(#"{"error":"unavailable"}"#.utf8)) == nil)
    }

    @Test("A saved editor cannot retarget another profile or authentication generation")
    func scopeFence() {
        let server = StoredHermesServer(address: "https://example.test", username: "test",
                                        password: "", installID: "fixture", version: nil, profile: "default")
        let owner = ConversationOwner(server)
        let generation = UUID()
        typealias Scope = ProfileView.IdentityScope
        let a = Scope(owner: owner, profile: "default", generation: generation, connected: true)
        let b = Scope(owner: owner, profile: "other", generation: generation, connected: true)
        let reconnected = Scope(owner: owner, profile: "default", generation: UUID(), connected: true)
        let disconnected = Scope(owner: owner, profile: "default", generation: generation, connected: false)
        #expect(a.permitsWrite(loaded: a, opened: a))
        #expect(!a.permitsWrite(loaded: nil, opened: a))
        #expect(!a.permitsWrite(loaded: a, opened: nil))
        #expect(!b.permitsWrite(loaded: b, opened: a))
        #expect(!reconnected.permitsWrite(loaded: reconnected, opened: a))
        #expect(!disconnected.permitsWrite(loaded: disconnected, opened: disconnected))
    }
}


@MainActor
@Suite("Consolidated scheduled-job presentation")
struct CocoCronAuditTests {
    @Test("Host repeat.times of one selects one-time artwork and cadence")
    func oneShotRepeat() {
        let job = CronJobsStore.job(from: ["id": "1", "schedule": ["kind": "interval", "minutes": 15],
                                          "repeat": ["times": 1, "completed": 0]])
        #expect(job?.kind == .once)
        #expect(job?.cadence == "One time")
        #expect(CronJobsStore.job(from: ["id": "2", "schedule": "0 9 * * *",
                                        "repeat": ["times": 2, "completed": 0]])?.kind == .calendar)
    }
}
