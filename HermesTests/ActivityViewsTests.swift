import Foundation
import CoreGraphics
import SwiftUI
import Testing
@testable import Hermes

/// Design checks for the Activity list rows, detail sheet and step detail
/// (27 Dec 2026 views pass). Fixtures are invented.
@MainActor
@Suite("Activity views")
struct ActivityViewsTests {
    // MARK: fixtures

    private func record(_ calls: [(name: String, args: [String: Any]?, verdict: ActivityWork.Verdict?)],
                        finished: Bool = true) -> ProfileActivity {
        var work = ActivityWork()
        work.reduce(.start)
        for (index, call) in calls.enumerated() {
            let operation = ActivityWork.operation(name: call.name, args: call.args)
            let id = "call-\(index)"
            work.reduce(.callStarted(id, operation.label, operation: operation))
            if let verdict = call.verdict {
                work.reduce(.callFinished(id, operation.label,
                                          .init(verdict: verdict, exitCode: verdict == .succeeded ? 0 : nil, processID: nil),
                                          wire: true, operation: operation))
            }
        }
        if finished { work.reduce(.ending(.complete, userRow: nil)) }
        var activity = ProfileActivity(title: "Fixture", summary: "")
        work.project(&activity)
        activity.work = work
        if !finished { activity.complete = false }
        return activity
    }

    // MARK: row artwork (C19, item 3 and 4)

    @Test("Rows show distinct category artwork from the operations that ran")
    func categoryArtwork() {
        #expect(ActivityArtwork.rowKind(for: record([("terminal", ["command": "pwd"], .succeeded)])) == .code)
        #expect(ActivityArtwork.rowKind(for: record([("terminal", ["command": "git status"], .succeeded)])) == .code)
        #expect(ActivityArtwork.rowKind(for: record([("read_file", ["path": "notes.md"], .succeeded)])) == .files)
        #expect(ActivityArtwork.rowKind(for: record([("patch", ["path": "notes.md"], .failed)])) == .files)
        #expect(ActivityArtwork.rowKind(for: record([("web_search", ["query": "bike rental"], .succeeded)])) == .web)
        #expect(ActivityArtwork.rowKind(for: record([("delegate_task", ["goal": "Compare plans"], .succeeded)])) == .helpers)
        // The old classifier is kept for its callers and still answers task.
        #expect(ActivityArtwork.settledKind(for: record([("terminal", ["command": "pwd"], .succeeded)])) == .task)
    }

    @Test("Success-marked artwork still needs a confirmed receipt; a failed send keeps neutral mail artwork")
    func successNeedsConfirmation() {
        let failed = record([("mcp__gmail__send_email", ["to": "sam@example.com"], .failed)])
        #expect(ActivityArtwork.rowKind(for: failed) == .mailbox)
        let sent = record([("mcp__gmail__send_email", ["to": "sam@example.com"], .succeeded)])
        #expect(ActivityArtwork.rowKind(for: sent) == .mail)
        let running = record([("mcp__gmail__send_email", ["to": "sam@example.com"], nil)], finished: false)
        #expect(ActivityArtwork.rowKind(for: running) == .mailbox, "no success art before a confirmed receipt")
    }

    @Test("A running web row shows the globe, like the settled row")
    func runningWebShowsGlobe() {
        let running = record([("web_search", ["query": "bike rental"], nil)], finished: false)
        #expect(running.showsActivityMotion)
        #expect(ActivityArtwork.rowKind(for: running) == .web)
        let runningCommand = record([("terminal", ["command": "ls"], nil)], finished: false)
        #expect(ActivityArtwork.rowKind(for: runningCommand) == .code)
    }

    @Test("Every category artwork has its own probe name")
    func distinctProbeNames() {
        let kinds: [ActivityArtwork.Kind] = [.web, .task, .mail, .reminder, .routine, .artifact, .message,
                                             .calendar, .mailbox, .schedule, .files, .code, .helpers]
        let names = kinds.map { ActivityArtwork(kind: $0).probeName }
        #expect(Set(names).count == kinds.count)
    }

    @Test("Category glyphs are optically centred on the 44 pt disc")
    func glyphsAreCentred() throws {
        for kind in [ActivityArtwork.Kind.task, .files, .code, .mailbox, .schedule, .helpers] {
            let renderer = ImageRenderer(content: ActivityArtwork(kind: kind).environment(\.colorScheme, .dark))
            renderer.scale = 3
            let image = try #require(renderer.cgImage)
            let width = image.width, height = image.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                                 bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
            for y in 0..<height { for x in 0..<width {
                let i = (y * width + x) * 4
                // The lavender glyph (213,219,252); the disc never reaches it.
                if pixels[i + 2] > 225 && pixels[i] > 185 && pixels[i + 1] > 190 {
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }}
            #expect(maxX > minX, "\(kind) draws a glyph")
            let centreX = Double(minX + maxX + 1) / 2 / 3, centreY = Double(minY + maxY + 1) / 2 / 3
            #expect(abs(centreX - 22) <= 0.75, "\(kind) horizontal centre \(centreX)")
            #expect(abs(centreY - 22) <= 0.75, "\(kind) vertical centre \(centreY)")
        }
    }

    // MARK: one MAIN timeline (C12, item 1)

    @Test("Delivered files attach to the step that produced them; nothing becomes a parallel section")
    func mainTimelineFoldsSections() {
        let first = ProfileStep(title: "Read notes", detail: "Read the notes")
        let second = ProfileStep(title: "Wrote summary", detail: "Saved the summary")
        let orphanID = UUID()
        let deliverables = [ActivityPresentation.Deliverable(name: "summary.md", confirmed: true, stepID: second.id),
                            ActivityPresentation.Deliverable(name: "extra.csv", confirmed: true, stepID: orphanID)]
        let plan = [ActivityWork.PlanItem(content: "Share the summary", status: "pending")]
        let findings = [SemanticActivity.Highlight(text: "Two notes were empty", basis: .confirmed)]
        let items = ActivityDetail.mainItems(steps: [first, second], work: nil, plan: plan,
                                             findings: findings, deliverables: deliverables)
        let ids = items.map(\.id)
        #expect(ids == [first.id.uuidString, second.id.uuidString, "file-1-extra.csv", "plan-0", "finding-0"])
        let files = ActivityDetail.deliveredFiles(deliverables, steps: [first, second])
        #expect(files[second.id] == ["summary.md"])
        #expect(files[first.id] == nil)
    }

    @Test("A plan item marked done is intent, never the green confirmed ring")
    func planRings() {
        #expect(ActivityDetail.planRingState("completed") == .planned)
        #expect(ActivityDetail.planRingState("in_progress") == .running)
        #expect(ActivityDetail.planRingState("pending") == .pending)
        #expect(ActivityDetail.planRingState("cancelled") == .pending)
        // Nothing keeps spinning once the work has ended.
        #expect(ActivityDetail.planRingState("in_progress", live: false) == .pending)
        #expect(ActivityDetail.planStatusText("in_progress", live: false) == "Not finished")
        #expect(ActivityDetail.planStatusText("cancelled", live: false) == "Not done")
        #expect(ActivityDetail.ringState(.done) == .done)
        #expect(ActivityDetail.ringState(.failed) == .failed)
        #expect(ActivityDetail.ringState(.current) == .running)
        #expect(ActivityDetail.ringState(.pending) == .pending)
    }

    // MARK: step detail (C11, item 1)

    @Test("A raw command line moves behind the technical disclosure")
    func commandBehindDisclosure() throws {
        let raw = "ls -la /tmp/fixture | head -5"
        let activity = record([("terminal", ["command": raw], .succeeded)])
        let work = try #require(activity.work)
        let call = try #require(work.calls.first)
        let invocation = try #require(call.invocation, "the recorded command line")
        let detail = try #require(work.stepDetail(call.row))
        let action = StepDetailView.displayAction(detail, call: call, running: false)
        #expect(!action.contains(invocation), "explanation leads with words, not the command: \(action)")
        let step = try #require(activity.steps.first)
        let technical = StepDetailView.technicalEntries(detail, call: call, step: step)
        #expect(technical.first?.label == "Command")
        #expect(technical.first?.value == invocation)
    }

    @Test("Reading steps keep their recorded explanation")
    func readingKeepsAction() throws {
        let activity = record([("read_file", ["path": "GOAL.md"], .succeeded)])
        let work = try #require(activity.work)
        let call = try #require(work.calls.first)
        let detail = try #require(work.stepDetail(call.row))
        #expect(StepDetailView.displayAction(detail, call: call, running: false) == detail.action)
    }

    @Test("Inline code is monospaced in the quieter code tone")
    func inlineCodeStyling() {
        let styled = ActivityStyle.inlineCode("Read `GOAL.md` first", scheme: .dark)
        let code = styled.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
        #expect(code.count == 1)
        #expect(code.first?.foregroundColor == ActivityStyle.inlineCode.color(.dark))
        #expect(String(styled.characters) == "Read GOAL.md first")
    }

    // MARK: badge (C13, item 5)

    @Test("A completed turn with failed or unresolved steps shows a qualified badge, not a bare Complete")
    func qualifiedBadge() {
        let clean = ProfileActivity(title: "Fixture", summary: "")
        #expect(ActivityBadgeCopy.qualifier(for: clean) == nil)
        var partial = clean
        partial.steps = [ProfileStep(title: "Check", detail: "Not confirmed", state: .pending),
                         ProfileStep(title: "Edit", detail: "Failed", state: .failed)]
        #expect(ActivityDetail.badgeLabel(partial) == "Complete")
        #expect(ActivityBadgeCopy.qualifier(for: partial) == "1 step failed, 1 step unconfirmed")
        partial.outcome = "Failed"
        #expect(ActivityBadgeCopy.qualifier(for: partial) == nil, "a host outcome already says how it ended")
        var running = clean
        running.complete = false
        running.steps = partial.steps
        #expect(ActivityBadgeCopy.qualifier(for: running) == nil)
    }

    @Test("Unresolved delegated work qualifies the badge")
    func dependentQualifier() {
        var activity = record([("delegate_task", ["goal": "Compare plans"], .succeeded)])
        activity.work?.children["child"] = .running
        #expect(ActivityBadgeCopy.qualifier(for: activity)?.contains("pending") == true)
    }

    // MARK: colour roles and pitch (item 2)

    private func luminance(_ hex: UInt32) -> Double {
        func channel(_ value: UInt32) -> Double {
            let c = Double(value) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel((hex >> 16) & 0xFF) + 0.7152 * channel((hex >> 8) & 0xFF) + 0.0722 * channel(hex & 0xFF)
    }

    private func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let (l1, l2) = (luminance(a), luminance(b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    @Test("Dark roles match the reference samples")
    func darkRolesMatchReference() {
        #expect(ActivityStyle.secondary.dark == 0xA0A0A0)
        #expect(ActivityStyle.detailTime.dark == 0xA3A2A8)
        #expect(ActivityStyle.rowSubtitle.dark == 0x94969A)
        #expect(ActivityStyle.rowTime.dark == 0x646568)
        #expect(ActivityStyle.ringSuccess.dark == 0x56AE62)
        #expect(ActivityStyle.ringFailure.dark == 0xC5504B)
        #expect(ActivityStyle.chevron.dark == 0x7F7F82)
    }

    @Test("Light roles are derived with accessible contrast on white")
    func lightRolesAreAccessible() {
        typealias S = ActivityStyle
        for tone in [S.secondary, S.detailTime, S.rowSubtitle, S.rowTime, S.inlineCode] {
            #expect(contrast(tone.light, 0xFFFFFF) >= 4.5, "text tone \(String(tone.light, radix: 16))")
        }
        for tone in [S.ringSuccess, S.ringFailure, S.ringRunning, S.chevron] {
            #expect(contrast(tone.light, 0xFFFFFF) >= 3, "graphic tone \(String(tone.light, radix: 16))")
        }
        // Increased Contrast lifts the quiet dark row time to readable text.
        #expect(contrast(ActivityStyle.rowTime.darkIncreased ?? 0, 0x0A0A0A) >= 4.5)
    }

    @Test("Line pitch follows the reference measurements and scales with the font")
    func linePitch() {
        #expect(abs(ActivityStyle.copyPitch * 15 - 18.7) < 0.05)
        #expect(abs(ActivityStyle.titlePitch * 17 - 20.7) < 0.05)
        #expect(abs(ActivityStyle.stepTitlePitch * 13 - 16) < 0.05)
        #expect(abs(ActivityStyle.stepDetailPitch * 13 - 18.7) < 0.05)
        #expect(abs(ActivityStyle.bulletPitch * 15 - 21.7) < 0.05)
    }
}
