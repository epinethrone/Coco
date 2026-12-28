import Foundation
import Testing
@testable import Hermes

/// The semantic quality and reliability pass: the evidence lifecycle, the
/// one final title reconsideration, evidence-cited grounding, targeted
/// secret masking, the shared narration queue, and collapsed status
/// checks. Every model answer comes from an injected fake writer; these
/// tests say nothing about real model quality (see
/// `ActivityOnDeviceEvaluation` for that).
@MainActor
@Suite(.serialized)
struct ActivityQualityPassTests {
    typealias Writer = ActivitySemanticTests.FakeSemanticWriter

    // MARK: - Helpers

    func waitUntil(_ timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func settle() async { try? await Task.sleep(for: .milliseconds(200)) }

    func store(_ writer: WorkNarrationWriter) -> PresenceStore {
        let presence = PresenceStore(persistHistory: false)
        ActivityNarrationRuntime.installIfNeeded(for: presence, writer: writer, refinementInterval: .zero)
        return presence
    }

    func op(_ name: String, _ args: [String: Any]) -> ActivityWork.Operation { ActivityWork.operation(name: name, args: args) }

    /// A work record whose calls ran through the real reducer. A nil
    /// verdict leaves the call started and unfinished.
    func work(prompt: String, calls: [(String, ActivityWork.Operation, ActivityWork.Verdict?)],
              reported: String? = nil, settled: Bool = true) -> ActivityWork {
        var work = ActivityWork(submission: "q", intent: ActivityWork.intentTitle(prompt))
        work.objective = ActivityWork.objective(prompt)
        work.reduce(.start)
        for (id, operation, verdict) in calls {
            work.reduce(.callStarted(id, operation.label, operation: operation))
            if let verdict {
                work.reduce(.callFinished(id, operation.label, .init(verdict: verdict, exitCode: verdict == .failed ? 1 : 0),
                                          wire: true, operation: operation))
            }
        }
        work.reportedResult = reported
        if settled { work.reduce(.ending(.complete, userRow: nil)) }
        return work
    }

    func brief(_ work: ActivityWork, title: String? = nil, wantsTitle: Bool = false) -> SemanticBrief {
        SemanticBrief.make(record: UUID(), work: work, context: SemanticContext(), wantsTitle: wantsTitle,
                           currentTitle: title ?? work.deterministicTitle)
    }

    // MARK: - 1. Evidence lifecycle

    @Test func newCueNoteAndResultSummaryEachStartOneNewRequestAndNothingElseDoes() async throws {
        let writer = Writer()
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|lifecycle", prompt: "Investigate the sidebar layout jump",
                                          submission: "q1", legacy: false)
        let read = op("read_file", ["path": "SidebarLayout.swift"])
        presence.updateWork(id) { work in
            work.reduce(.start)
            work.reduce(.callStarted("r1", read.label, operation: read))
            work.reduce(.callFinished("r1", read.label, .init(verdict: .succeeded), wire: true, operation: read))
        }
        await waitUntil { !writer.briefs.isEmpty }
        await settle()
        var asked = writer.briefs.count

        // A new reasoning-derived cue is new evidence.
        presence.noteReasoning("I'll trace how the sidebar height is cached before changing anything. ", record: id)
        await waitUntil { writer.briefs.count > asked }
        #expect(writer.briefs.count == asked + 1)
        #expect(writer.briefs.last?.intentCues.count == 1)
        asked = writer.briefs.count

        // The same cue again, or only reworded in case and punctuation, is not.
        presence.noteReasoning("I'll trace how the sidebar height is cached before changing anything. ", record: id)
        presence.noteReasoning("i'll trace how the sidebar height is cached before changing anything! ", record: id)
        await settle()
        #expect(writer.briefs.count == asked)

        // A progress note the agent wrote is new evidence.
        presence.update(id) { $0.steps.append(ProfileStep(title: "I'll check the cache invalidation next", detail: "", isNote: true)) }
        presence.semanticEvidenceChanged(id)
        await waitUntil { writer.briefs.count > asked }
        #expect(writer.briefs.count == asked + 1)
        #expect(writer.briefs.last?.progressNotes.contains { $0.contains("cache invalidation") } == true)
        asked = writer.briefs.count
        presence.semanticEvidenceChanged(id)
        await settle()
        #expect(writer.briefs.count == asked, "an unchanged note starts nothing")

        // The host's own summary of a result is new evidence.
        presence.updateWork(id) { $0.calls[0].result?.hostSummary = "Read 240 lines of the layout" }
        await waitUntil { writer.briefs.count > asked }
        #expect(writer.briefs.count == asked + 1)
        #expect(writer.briefs.last?.operations.first?.result?.contains("240") == true)
        asked = writer.briefs.count

        // Rewording noise in it starts nothing.
        presence.updateWork(id) { $0.calls[0].result?.hostSummary = "read 240 lines of the layout." }
        await settle()
        #expect(writer.briefs.count == asked)

        // A new output digest is new evidence.
        presence.updateWork(id) { $0.calls[0].result?.excerpt = "File read: 240 lines, 9,120 bytes. Content not kept." }
        await waitUntil { writer.briefs.count > asked }
        #expect(writer.briefs.count == asked + 1)
    }

    @Test func revisionCoversEveryLayerAndKeepsNoText() throws {
        let read = op("read_file", ["path": "SidebarLayout.swift"])
        var base = work(prompt: "Investigate the sidebar layout jump", calls: [("r1", read, .succeeded)], settled: false)
        let plain = SemanticRevision.of(base)
        let cue = "I'll trace how the sidebar height is cached before changing anything"
        let withCue = SemanticRevision.of(base, context: SemanticContext(intentCues: [cue]))
        let reworded = SemanticRevision.of(base, context: SemanticContext(intentCues: [cue.uppercased() + "!"]))
        #expect(withCue != plain)
        #expect(withCue == reworded)
        #expect(SemanticRevision.base(withCue) == plain)
        #expect(SemanticRevision.of(base, context: SemanticContext(progressNotes: ["Checking the cache next"])) != plain)

        base.calls[0].result?.hostSummary = "Read 240 lines"
        let summarized = SemanticRevision.of(base)
        #expect(summarized != plain)
        #expect(SemanticRevision.base(summarized) == plain)
        base.calls[0].result?.excerpt = "File read: 240 lines. Content not kept."
        #expect(SemanticRevision.of(base) != summarized)

        // Generated step copy is its own layer; the core ignores it.
        let before = SemanticRevision.of(base)
        let key = try #require(StepCopy.key(base.calls[0]))
        base.calls[0].stepCopy = StepCopy(title: "Read the layout", result: nil, bullets: ["240 lines"], completion: key)
        let after = SemanticRevision.of(base)
        #expect(after != before)
        #expect(SemanticRevision.core(after) == before)

        // Only digests are kept: no text from the evidence is in a revision.
        for text in ["cached", "sidebar", "240", "Content not kept"] {
            #expect(!SemanticRevision.of(base, context: SemanticContext(intentCues: [cue])).contains(text))
        }
        // A settled record's cues are released with it and do not matter.
        var done = base
        done.reduce(.ending(.complete, userRow: nil))
        #expect(SemanticRevision.of(done, context: SemanticContext(intentCues: [cue])) == SemanticRevision.of(done))
    }

    @Test func copyWrittenBeforeTheLayeredRevisionStaysValidWhenSettled() throws {
        let read = op("read_file", ["path": "SidebarLayout.swift"])
        var done = work(prompt: "Investigate the sidebar layout jump", calls: [("r1", read, .succeeded)])
        done.calls[0].result?.hostSummary = "Read 240 lines"
        let old = SemanticRevision.base(SemanticRevision.of(done))
        #expect(SemanticRevision.covers(stored: old, work: done, purpose: .final))
        #expect(!SemanticRevision.covers(stored: old, work: done, purpose: .live))
        var changed = done
        changed.reportedResult = "A different result"
        #expect(!SemanticRevision.covers(stored: old, work: changed, purpose: .final))
    }

    // MARK: - 2. One deliberate final title reconsideration

    func titleWriter(review: String?) -> Writer {
        let writer = Writer()
        writer.respond = { brief in
            if brief.titleReview { return review.map { SemanticDraft(title: $0) } ?? SemanticDraft() }
            return brief.wantsTitle ? SemanticDraft(title: "Investigate sidebar layout jump") : nil
        }
        return writer
    }

    func runToFinal(_ presence: PresenceStore, _ id: UUID) {
        let read = op("read_file", ["path": "SidebarLayout.swift"])
        let patch = op("patch", ["path": "SidebarLayout.swift"])
        presence.updateWork(id) { work in
            work.reduce(.start)
            work.reduce(.callStarted("r1", read.label, operation: read))
            work.reduce(.callFinished("r1", read.label, .init(verdict: .succeeded), wire: true, operation: read))
        }
    }

    func finish(_ presence: PresenceStore, _ id: UUID, result: String) {
        let patch = op("patch", ["path": "SidebarLayout.swift"])
        presence.updateWork(id) { work in
            work.reduce(.callStarted("p1", patch.label, operation: patch))
            work.reduce(.callFinished("p1", patch.label, .init(verdict: .succeeded), wire: true, operation: patch))
            work.reportedResult = result
            work.reduce(.ending(.complete, userRow: nil))
        }
    }

    @Test func finalTitleIsReconsideredOnceFromTheCompleteEvidence() async throws {
        let writer = titleWriter(review: "Fix stale sidebar layout height")
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|review", prompt: "Investigate the sidebar layout jump",
                                          submission: "q2", legacy: false)
        runToFinal(presence, id)
        await waitUntil { presence.activity(id)?.work?.semantic?.title == "Investigate sidebar layout jump" }
        #expect(writer.briefs.filter(\.titleReview).isEmpty, "no reconsideration while the work is live")
        finish(presence, id, result: "The jump came from a stale cached height in the sidebar layout, which I patched.")
        await waitUntil { presence.activity(id)?.title == "Fix stale sidebar layout height" }
        #expect(presence.activity(id)?.title == "Fix stale sidebar layout height")
        #expect(presence.activity(id)?.work?.semantic?.titleReviewed == true)
        #expect(writer.briefs.filter(\.titleReview).allSatisfy { $0.purpose == .final })
        // Once only: more reconciliation never asks for a title again.
        let reviews = writer.briefs.filter(\.titleReview).count
        presence.updateWork(id) { $0.reportedResult = "The jump came from a stale cached height in the sidebar layout." }
        presence.semanticEvidenceChanged(id)
        await settle()
        #expect(writer.briefs.filter(\.titleReview).count == reviews)
        #expect(presence.activity(id)?.title == "Fix stale sidebar layout height")
    }

    @Test func anEquivalentFinalTitleKeepsTheEstablishedOne() async throws {
        let writer = titleWriter(review: "investigate the sidebar layout jump")
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|same", prompt: "Investigate the sidebar layout jump",
                                          submission: "q3", legacy: false)
        runToFinal(presence, id)
        await waitUntil { presence.activity(id)?.work?.semantic?.title == "Investigate sidebar layout jump" }
        finish(presence, id, result: "I patched the layout.")
        await waitUntil { presence.activity(id)?.work?.semantic?.titleReviewed == true }
        #expect(presence.activity(id)?.title == "Investigate sidebar layout jump", "no flicker for the same meaning")
        #expect(presence.activity(id)?.work?.semantic?.titleReviewed == true)
        #expect(writer.briefs.filter(\.titleReview).count == 1)
    }

    @Test func aRejectedFinalTitleIsNeverShown() async throws {
        // The request copied back, and a title with an unnamed credential.
        for bad in ["Investigate the sidebar layout jump", "Rotate the sidebar password"] {
            let writer = titleWriter(review: bad)
            let presence = store(writer)
            defer { ActivityNarrationRuntime.remove(for: presence) }
            let id = presence.newActivityWork(conversation: "srv|default|bad", prompt: "Investigate the sidebar layout jump",
                                              submission: "q4", legacy: false)
            runToFinal(presence, id)
            await waitUntil { presence.activity(id)?.work?.semantic?.title == "Investigate sidebar layout jump" }
            finish(presence, id, result: "I patched the layout.")
            await waitUntil { presence.activity(id)?.work?.semantic?.titleReviewed == true }
            #expect(presence.activity(id)?.title == "Investigate sidebar layout jump", "\(bad)")
        }
    }

    @Test func aStaleTitleReviewCannotOverwriteNewerEvidence() async throws {
        let writer = Writer()
        writer.hold = true
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|stale-review", prompt: "Investigate the sidebar layout jump",
                                          submission: "q5", legacy: false)
        runToFinal(presence, id)
        await waitUntil { !writer.pending.isEmpty }
        // Release everything asked so far, with the live title.
        while let index = writer.pending.indices.first(where: { writer.pending[$0].brief.titleReview == false }), index < writer.pending.count {
            writer.answer(index, SemanticDraft(title: "Investigate sidebar layout jump"))
            writer.pending.remove(at: index)
            await settle()
            if writer.pending.isEmpty { break }
        }
        finish(presence, id, result: "The jump came from a stale cached height.")
        await waitUntil { writer.briefs.contains { $0.titleReview } }
        let review = try #require(writer.pending.firstIndex { $0.brief.titleReview })
        // New evidence arrives before the review is answered.
        presence.updateWork(id) { $0.reportedResult = "The jump came from a stale cached height, and a second one." }
        await settle()
        writer.answer(review, SemanticDraft(title: "Fix stale sidebar layout height"))
        writer.pending.remove(at: review)
        await settle()
        #expect(presence.activity(id)?.title != "Fix stale sidebar layout height")
        // Superseded before it landed: the reconsideration may happen again.
        writer.hold = false
        writer.respond = { $0.titleReview ? SemanticDraft(title: "Fix stale sidebar layout height") : nil }
        for entry in writer.pending { entry.resume.resume(returning: nil) }
        writer.pending.removeAll()
        presence.updateWork(id) { $0.reportedResult = "The jump came from a stale cached height in the sidebar layout." }
        await waitUntil { presence.activity(id)?.title == "Fix stale sidebar layout height" }
        #expect(presence.activity(id)?.title == "Fix stale sidebar layout height")
    }

    // MARK: - 3. Evidence-cited grounding

    func testsBrief(_ calls: [(String, ActivityWork.Operation, ActivityWork.Verdict?)], reported: String? = nil) -> SemanticBrief {
        brief(work(prompt: "Run the tests and fix the failures", calls: calls, reported: reported), title: "Run the tests")
    }

    @Test func aSupportedClaimThatCitesItsOperationIsAccepted() throws {
        let b = testsBrief([("t1", op("terminal", ["command": "pytest"]), .succeeded)])
        #expect(b.operations.map(\.ref) == ["e1"])
        #expect(b.prompt.contains("e1 [succeeded]"))
        let draft = SemanticDraft(subtitle: "Checked the test results and they passed", summary: "I checked the test results and they passed.",
                                  subtitleEvidence: ["e1"], summaryEvidence: ["e1"])
        let accepted = SemanticValidator.validate(draft, brief: b)
        #expect(accepted.summary == "I checked the test results and they passed.")
        #expect(accepted.subtitle != nil)
    }

    @Test func aClaimWithAnInventedOrMissingEvidenceIdIsRejected() throws {
        let b = testsBrief([("t1", op("terminal", ["command": "pytest"]), .succeeded)])
        for evidence in [["e9"], ["e1", "e2"], [], ["pytest"]] {
            let draft = SemanticDraft(subtitle: "Checked the test results and they passed", summary: "I checked the test results and they passed.",
                                      subtitleEvidence: evidence, summaryEvidence: evidence)
            let accepted = SemanticValidator.validate(draft, brief: b)
            #expect(accepted.summary == nil, "\(evidence)")
            #expect(accepted.subtitle == nil, "\(evidence)")
        }
    }

    @Test func aFailedOperationCitedAsSuccessIsRejectedButTheFailureStaysHonest() throws {
        let b = testsBrief([("t1", op("terminal", ["command": "pytest"]), .failed)])
        let claim = SemanticValidator.validate(
            SemanticDraft(summary: "I checked the test results and they passed.", summaryEvidence: ["e1"]), brief: b)
        #expect(claim.summary == nil)
        let honest = SemanticValidator.validate(
            SemanticDraft(summary: "I checked the test results, which failed with exit code 1.", summaryEvidence: ["e1"]), brief: b)
        #expect(honest.summary?.lowercased().contains("failed") == true)
    }

    @Test func aNegatedSuccessWordIsNotASuccessClaim() throws {
        #expect(SemanticValidator.successClaims("the invoice was not sent").isEmpty)
        #expect(SemanticValidator.successClaims("it never actually completed").isEmpty)
        #expect(SemanticValidator.successClaims("the invoice was sent") == ["sent"])
        let b = brief(work(prompt: "Send the invoice to the accountant",
                           calls: [("m1", op("mcp__gmail__send_email", ["to": "a@example.com"]), .failed)]), wantsTitle: false)
        let accepted = SemanticValidator.validate(
            SemanticDraft(summary: "I tried to send the email, but it was not sent because the server rejected it.",
                          summaryEvidence: []), brief: b)
        #expect(accepted.summary != nil)
        let wrong = SemanticValidator.validate(
            SemanticDraft(summary: "I sent the email to the accountant.", summaryEvidence: []), brief: b)
        #expect(wrong.summary == nil)
    }

    @Test func aReadCannotConfirmAFixAndAnInventedNumberIsRejected() throws {
        let b = testsBrief([("r1", op("read_file", ["path": "Notifications.swift"]), .succeeded),
                            ("t1", op("terminal", ["command": "pytest"]), .succeeded)])
        // Reading the file does not back a fix.
        let fix = SemanticValidator.validate(
            SemanticDraft(summary: "I fixed the notification filter.", summaryEvidence: ["e1"]), brief: b)
        #expect(fix.summary == nil)
        // A count that no cited result carries.
        let count = SemanticValidator.validate(
            SemanticDraft(summary: "I checked the test results and 12 tests passed.", summaryEvidence: ["e2"]), brief: b)
        #expect(count.summary == nil)
        // A count the result does carry is fine.
        var counted = work(prompt: "Run the tests and fix the failures",
                           calls: [("t1", op("terminal", ["command": "pytest"]), .succeeded)])
        counted.calls[0].result?.hostSummary = "12 passed in 0.4s"
        let withCount = SemanticBrief.make(record: UUID(), work: counted, context: SemanticContext(), wantsTitle: false,
                                           currentTitle: "Run the tests")
        let supported = SemanticValidator.validate(
            SemanticDraft(summary: "I checked the test results and 12 tests passed.", summaryEvidence: ["e1"]), brief: withCount)
        #expect(supported.summary != nil)
    }

    @Test func highlightsCiteTheirOperationsAndFailuresStayIndividuallyHonest() throws {
        let b = testsBrief([("t1", op("terminal", ["command": "pytest"]), .failed),
                            ("r1", op("read_file", ["path": "Notifications.swift"]), .succeeded)])
        let accepted = SemanticValidator.validate(SemanticDraft(highlights: [
            .init(text: "Test results passed", basis: "confirmed", evidence: ["e1"]),
            .init(text: "Read Notifications.swift", basis: "confirmed", evidence: ["e2"]),
            .init(text: "Read Notifications.swift", basis: "confirmed", evidence: ["e7"]),
            .init(text: "Test results failed", basis: "failed", evidence: ["e1"]),
            .init(text: "Read Notifications.swift", basis: "failed", evidence: ["e2"]),
        ]), brief: b)
        #expect(accepted.highlights.map(\.text) == ["Read Notifications.swift", "Test results failed"])
    }

    @Test func aWriterThatDoesNotCiteIsHeldToTheOlderChecksAndFallsBack() async throws {
        let b = testsBrief([("t1", op("terminal", ["command": "pytest"]), .succeeded)])
        let accepted = SemanticValidator.validate(SemanticDraft(summary: "I checked the test results and they passed."), brief: b)
        #expect(accepted.summary != nil, "an uncited line is held to the word and number checks")
        let none = SemanticValidator.validate(nil, brief: b)
        #expect(!none.hasCopy, "no draft keeps the deterministic copy")
    }

    // MARK: Step copy grounding

    func stepBrief(excerpt: String?, summary: String? = nil, status: String = "succeeded", exit: Int? = 0) -> StepBrief {
        StepBrief(record: UUID(), callID: "t1", completion: "2|succeeded|0", execution: nil, label: "Running pytest",
                  kind: "command", status: status, exitCode: exit, invocation: "pytest", location: nil,
                  hostSummary: summary, matches: nil, excerpt: excerpt, task: "Run the tests")
    }

    @Test func stepClaimsMustQuoteTheStepsOwnEvidence() throws {
        let b = stepBrief(excerpt: "Exit code 0.\n3 passed in 0.12s")
        #expect(StepBrief.instructions.contains("word for word"))
        let good = StepDraft(title: "Ran the pytest suite", result: "3 tests passed", bullets: ["3 tests passed"],
                             resultSupport: "3 passed in 0.12s", bulletSupport: ["3 passed in 0.12s"])
        let copy = try #require(StepValidator.validate(good, brief: b))
        #expect(copy.result == "3 tests passed")
        #expect(copy.bullets == ["3 tests passed"])

        // A quote the evidence does not contain, or a number it does not carry.
        let invented = StepDraft(title: "Ran the pytest suite", result: "40 tests passed", bullets: ["All 40 tests passed"],
                                 resultSupport: "40 passed", bulletSupport: ["40 passed"])
        let fallback = StepValidator.validate(invented, brief: b)
        #expect(fallback?.result == nil)
        #expect(fallback?.bullets.isEmpty != false)
        let borrowed = StepDraft(title: "Ran the pytest suite", result: "40 tests passed", bullets: [],
                                 resultSupport: "3 passed in 0.12s", bulletSupport: [])
        #expect(StepValidator.validate(borrowed, brief: b)?.result == nil, "the numbers must be the quote's own")
        // A writer that does not quote keeps the older number checks.
        let plain = StepDraft(title: "Ran the pytest suite", result: "3 tests passed", bullets: [])
        #expect(StepValidator.validate(plain, brief: b)?.result == "3 tests passed")
    }

    // MARK: - 4. Privacy without losing context

    func fixtures() -> [(label: String, text: String, secret: String)] {
        let long = String(repeating: "a1B2c3D4", count: 6)
        // A complete HS256 JWT (header.payload.signature) from the public
        // jwt.io demo. The segments are joined at runtime so the source does
        // not contain a literal three-part signed token; the fixture string is
        // still one real token, verified against the demo's public secret.
        let sampleJWT = [
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
            "eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4gRG9lIiwiaWF0IjoxNTE2MjM5MDIyfQ",
            "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c",
        ].joined(separator: ".")
        return [
            ("bearer", "curl -H 'Authorization: Bearer " + long + "' https://example.com/api", long),
            ("assignment", "export API_KEY=" + long + " && run", long),
            ("colon", "password: " + "hunter2hunter2" + " was set", "hunter2hunter2"),
            ("sk", "using key sk-" + String(repeating: "x", count: 30) + " for the call", String(repeating: "x", count: 30)),
            ("github", "token ghp_" + String(repeating: "Q", count: 36) + " expired", String(repeating: "Q", count: 36)),
            ("aws", "AKIA" + String(repeating: "7", count: 16) + " is the access key id", String(repeating: "7", count: 16)),
            ("jwt", "got " + sampleJWT + " back", sampleJWT),
            ("url", "cloning https://deploy:" + "s3cretpass" + "@example.com/repo.git now", "s3cretpass"),
        ]
    }

    @Test func secretValuesAreMaskedAndTheSurroundingContextStays() throws {
        for item in fixtures() {
            let masked = SecretMasker.mask(item.text)
            #expect(!masked.contains(item.secret), "\(item.label): \(masked)")
            #expect(masked.contains(SecretMasker.placeholder) || masked.contains("[redacted"), "\(item.label): \(masked)")
            #expect(SecretMasker.carriesSecret(item.text), "\(item.label)")
            // Idempotent, and a masked line carries nothing more to mask.
            #expect(SecretMasker.mask(masked) == masked, "\(item.label)")
            #expect(!SecretMasker.carriesSecret(masked), "\(item.label)")
        }
        // The JWT row must be a real token whose asserted secret is really in
        // the input, and masking must replace the whole token, not a prefix.
        let jwt = fixtures().first { $0.label == "jwt" }!
        #expect(jwt.text.contains(jwt.secret), "jwt: the asserted secret must exist in the input")
        #expect(jwt.text.split(separator: ".").count == 3, "jwt: expected a header.payload.signature token")
        #expect(SecretMasker.mask(jwt.text) == "got [redacted] back", "jwt: \(SecretMasker.mask(jwt.text))")
        #expect(SecretMasker.mask("curl -H 'Authorization: Bearer " + String(repeating: "a1B2c3D4", count: 6) + "' https://example.com/api")
            .contains("https://example.com/api"))
        #expect(SecretMasker.mask("export API_KEY=" + String(repeating: "a1B2c3D4", count: 6) + " && run").hasSuffix("&& run"))
        let block = "start\n-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n-----END PRIVATE KEY-----\nafter"
        let maskedBlock = SecretMasker.mask(block)
        #expect(!maskedBlock.contains("MIIEvQ"))
        #expect(maskedBlock.hasPrefix("start") && maskedBlock.hasSuffix("after"))
    }

    @Test func wordsAboutCredentialsAreContextNotSecrets() throws {
        for line in ["Investigate password storage", "password reset email sent", "Fix the token handling",
                     "Checked how secrets are stored in the keychain", "The password policy was updated", "token count: 5"] {
            #expect(!SecretMasker.carriesSecret(line), "\(line)")
            #expect(ActivityRedaction.text(line, limit: 200) == line, "\(line)")
        }
        #expect(ActivityRedaction.text("Authorization: Bearer " + String(repeating: "a1B2c3D4", count: 6), limit: 200) == nil,
                "a line that is only a secret is dropped")
    }

    @Test func aPasswordStorageTaskKeepsItsTitleAndContext() async throws {
        let prompt = "Investigate how the app stores the password"
        let title = try #require(WorkNarration.deterministicTitle(intent: prompt, plan: []))
        #expect(title.lowercased().contains("password"), "\(title)")

        let writer = Writer()
        writer.respond = { $0.wantsTitle ? SemanticDraft(title: "Investigate password storage") : nil }
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        let id = presence.newActivityWork(conversation: "srv|default|password", prompt: prompt, submission: "q6", legacy: false)
        let read = op("read_file", ["path": "Keychain.swift"])
        presence.updateWork(id) { work in
            work.reduce(.start)
            work.reduce(.callStarted("r1", read.label, operation: read))
        }
        await waitUntil { presence.activity(id)?.title == "Investigate password storage" }
        #expect(presence.activity(id)?.title == "Investigate password storage")

        // The same word, invented for a task that never named it, is not.
        let other = brief(work(prompt: "Tidy the downloads folder", calls: [("l1", op("list_files", ["path": "Downloads"]), .succeeded)]),
                          wantsTitle: true)
        #expect(SemanticValidator.validate(SemanticDraft(title: "Reset downloads password"), brief: other).title == nil)
    }

    @Test func aTitleIsAShortImperativePhraseNotAReportOrAList() throws {
        let b = brief(work(prompt: "Investigate how the app stores the password and whether it is safe",
                           calls: [("r1", op("read_file", ["path": "Keychain.swift"]), .succeeded)]),
                      wantsTitle: true)
        #expect(SemanticValidator.validate(SemanticDraft(title: "Investigate password storage"), brief: b).title == "Investigate password storage")
        for bad in ["Investigated password storage method", "Investigating password storage",
                    "Investigate password storage in the keychain and report whether it is safe to keep"] {
            #expect(SemanticValidator.validate(SemanticDraft(title: bad), brief: b).title == nil, "\(bad)")
        }
        #expect(SemanticValidator.isImperativeShape("Embed the keychain wrapper"))
        #expect(!SemanticValidator.isImperativeShape("Password"))
    }

    @Test func stepExcerptsAreMinimalStructuredAndBounded() throws {
        let content = String(repeating: "private line of the file\n", count: 500)
        let file = try #require(StepEvidence.digest(name: "read_file", object: ["content": content, "total_lines": 500],
                                                    output: content, exitCode: nil))
        #expect(file.contains("500 lines") && file.contains("Content not kept"))
        #expect(!file.contains("private"))

        let hits = (0..<9).map { ["path": "/Users/someone/src/File\($0 % 4).swift", "line": $0, "content": "match text"] }
        let search = try #require(StepEvidence.digest(name: "search_files", object: ["matches": hits],
                                                      output: "ignored", exitCode: nil))
        #expect(search.contains("9 matches"), "\(search)")
        #expect(search.contains("File0.swift") && !search.contains("someone") && !search.contains("match text"))

        let mail = try #require(StepEvidence.digest(name: "mcp__gmail__search_emails",
                                                    object: ["messages": [["subject": "Salary details"], ["subject": "Lunch"]]],
                                                    output: "Salary details\nLunch", exitCode: nil))
        #expect(mail.contains("2 items") && !mail.contains("Salary"))

        let output = (0..<400).map { "line \($0) token=abcdefghijklmnop1234 ok" }.joined(separator: "\n")
        let terminal = try #require(StepEvidence.digest(name: "terminal", object: nil, output: output, exitCode: 2))
        #expect(terminal.hasPrefix("Exit code 2."))
        #expect(terminal.count <= StepEvidence.excerptLimit + 40)
        #expect(terminal.contains("line 399"), "the tail of the output is kept")
        #expect(!terminal.contains("abcdefghijklmnop1234"))
        #expect(terminal.contains("token="), "the key stays as context")
    }

    @Test func nothingSensitiveIsPersistedFromAResult() throws {
        let long = String(repeating: "a1B2c3D4", count: 6)
        let result = ActivityWork.Result.decode([
            "name": "terminal", "is_error": false,
            "result": ["output": "starting\nAuthorization: Bearer \(long)\napi_key=\(long)\ndone", "exit_code": 0],
            "summary": "Deployed with password=\(long) to /Users/someone/app",
        ])
        let data = try JSONEncoder().encode(result)
        let stored = String(decoding: data, as: UTF8.self)
        #expect(!stored.contains(long))
        #expect(!stored.contains("someone"))
        #expect(stored.contains("done"))
    }

    // MARK: - 5. One resource-aware queue

    @MainActor final class Box {
        var order: [String] = []
        var open = false
        var cancelled = false
        func wait() async { while !open { try? await Task.sleep(for: .milliseconds(5)) } }
    }

    func blocked(_ queue: NarrationQueue, _ box: Box) async {
        queue.enqueue(key: "block", priority: { .detailOther }) { box.order.append("block"); await box.wait() }
        await waitUntil { box.order == ["block"] }
    }

    @Test func theQueueRunsMoreUrgentWorkFirst() async throws {
        let queue = NarrationQueue(capacity: 1)
        let box = Box()
        await blocked(queue, box)
        queue.enqueue(key: "d", priority: { .detailOther }) { box.order.append("details of others") }
        queue.enqueue(key: "s", priority: { .summaryOther }) { box.order.append("summary of another") }
        queue.enqueue(key: "l", priority: { .liveFocus }) { box.order.append("live visible") }
        queue.enqueue(key: "f", priority: { .finalFocus }) { box.order.append("final visible") }
        queue.enqueue(key: "v", priority: { .detailFocus }) { box.order.append("visible details") }
        #expect(queue.inFlight == 1)
        box.open = true
        await waitUntil { box.order.count == 6 }
        #expect(box.order == ["block", "final visible", "live visible", "summary of another", "visible details", "details of others"])
    }

    @Test func theQueueCoalescesByKeyAndCancelsSupersededWork() async throws {
        let queue = NarrationQueue(capacity: 1)
        let box = Box()
        await blocked(queue, box)
        queue.enqueue(key: "a/summary", priority: { .summaryOther }) { box.order.append("first") }
        queue.enqueue(key: "a/summary", priority: { .finalFocus }) { box.order.append("second") }
        queue.enqueue(key: "b/summary", priority: { .summaryOther }) { box.order.append("cancelled") }
        queue.cancel(key: "b/summary")
        queue.enqueue(key: "c/step/1", priority: { .detailOther }) { box.order.append("c1") }
        queue.enqueue(key: "c/step/2", priority: { .detailOther }) { box.order.append("c2") }
        queue.cancel(prefix: "c/")
        #expect(queue.waitingKeys == ["a/summary"])
        box.open = true
        await waitUntil { box.order.count == 2 }
        await settle()
        #expect(box.order == ["block", "second"], "one run per key, with the newest request")

        // Running work is cancelled too.
        let spinner = NarrationQueue(capacity: 1)
        let flag = Box()
        spinner.enqueue(key: "x/summary", priority: { .summaryOther }) {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            flag.cancelled = true
        }
        await waitUntil { spinner.inFlight == 1 }
        spinner.cancel(key: "x/summary")
        await waitUntil { flag.cancelled }
        #expect(flag.cancelled)
    }

    @Test func theLowestPriorityIsNeverStarved() async throws {
        let queue = NarrationQueue(capacity: 1)
        let box = Box()
        await blocked(queue, box)
        queue.enqueue(key: "low", priority: { .detailOther }) { box.order.append("low") }
        for index in 0..<40 {
            queue.enqueue(key: "high\(index)", priority: { .finalFocus }) { box.order.append("high\(index)") }
        }
        box.open = true
        await waitUntil(.seconds(5)) { box.order.count == 42 }
        let position = try #require(box.order.firstIndex(of: "low"))
        #expect(box.order.count == 42)
        #expect(position <= 3 * NarrationQueue.agingStride * 4 + 2, "low ran at \(position) of 42, after a bounded wait")
        #expect(position < 41, "not last")
    }

    @Test func theEngineNeverRunsMoreWritersThanItsCapacity() async throws {
        let writer = Writer()
        writer.hold = true
        let presence = store(writer)
        defer { ActivityNarrationRuntime.remove(for: presence) }
        for index in 0..<5 {
            _ = presence.newActivityWork(conversation: "srv|default|many\(index)", prompt: "Investigate the sidebar layout jump \(index)",
                                         submission: "m\(index)", legacy: false)
        }
        await waitUntil { writer.pending.count == ActivityNarrationEngine.capacity }
        await settle()
        #expect(writer.pending.count == ActivityNarrationEngine.capacity)
        writer.answer(0, nil)
        await waitUntil { writer.pending.count > ActivityNarrationEngine.capacity }
        #expect(writer.pending.count == ActivityNarrationEngine.capacity + 1, "the next one starts when one finishes")
    }

    // MARK: - 6. Collapsible status checks

    func monitorEntry(polls: [ActivityWork.Verdict?], note: Int? = nil) -> ProfileActivity {
        var work = ActivityWork(submission: "q", intent: "Monitor the sync")
        work.reduce(.start)
        let launch = op("terminal", ["command": "nohup ./sync.sh", "background": true])
        work.reduce(.callStarted("b1", launch.label, operation: launch))
        work.reduce(.callFinished("b1", launch.label, .init(verdict: .succeeded), wire: true, operation: launch))
        for (index, verdict) in polls.enumerated() {
            let poll = op("process_manage", ["action": "poll", "session_id": "bg1"])
            work.reduce(.callStarted("p\(index)", poll.label, operation: poll))
            if let verdict {
                work.reduce(.callFinished("p\(index)", poll.label, .init(verdict: verdict), wire: true, operation: poll))
            }
        }
        work.reduce(.ending(.complete, userRow: nil))
        var entry = ProfileActivity(kind: .task, title: "", summary: "", complete: false, conversation: "srv|default|m")
        work.project(&entry)
        entry.work = work
        if let note { entry.steps.insert(ProfileStep(title: "Still running", detail: "", isNote: true), at: note) }
        return entry
    }

    @Test func consecutiveStatusChecksCollapseIntoOneRow() throws {
        let entry = monitorEntry(polls: Array(repeating: ActivityWork.Verdict.succeeded, count: 8))
        #expect(entry.steps.count == 9)
        let rows = ActivityDetail.timelineRows(steps: entry.steps, work: entry.work)
        #expect(rows.count == 2, "the launch and one group")
        guard case .group(let group) = rows[1] else { Issue.record("expected a group"); return }
        #expect(group.title == "8 background status checks")
        #expect(group.state == .done)
        #expect(group.detail == "All confirmed")
        #expect(group.members.map(\.index) == Array(1...8), "every check keeps its own step index")

        let open = ActivityDetail.timelineRows(steps: entry.steps, work: entry.work, expanded: [group.id])
        #expect(open.count == 10, "expanded: the launch, the group and all eight checks")
    }

    @Test func aFailedOrUnconfirmedCheckIsNeverHiddenAndTheGroupSurfacesIt() throws {
        var polls = Array(repeating: ActivityWork.Verdict?.some(.succeeded), count: 6)
        polls.append(.failed)
        polls.append(nil)
        let entry = monitorEntry(polls: polls)
        let rows = ActivityDetail.timelineRows(steps: entry.steps, work: entry.work)
        guard case .group(let group) = rows[1] else { Issue.record("expected a group"); return }
        #expect(group.state == .failed, "a failure inside surfaces on the group")
        #expect(group.failed == 1 && group.unconfirmed + group.running == 1)
        #expect(group.detail.contains("1 failed"))
        // Collapsed: the launch, the group and the two checks that did not confirm.
        #expect(rows.count == 4)
        let visible = rows.compactMap { row -> ProfileStep? in if case .step(_, let step) = row { return step } else { return nil } }
        #expect(visible.map(\.state).contains(.failed))
        #expect(visible.filter { $0.state != .done }.count == 2, "the launch is confirmed; the two others are shown")
        // Nothing is lost: expanded, every operation is a row again.
        let all = ActivityDetail.timelineRows(steps: entry.steps, work: entry.work, expanded: [group.id])
        #expect(all.count == 2 + 8)
    }

    @Test func fewChecksAndNotesDoNotCollapse() throws {
        let two = monitorEntry(polls: [.succeeded, .succeeded])
        #expect(ActivityDetail.timelineRows(steps: two.steps, work: two.work).count == 3)
        // A note between checks ends a run: 2 + note + 2 is not a group.
        let split = monitorEntry(polls: Array(repeating: ActivityWork.Verdict.succeeded, count: 4), note: 3)
        let rows = ActivityDetail.timelineRows(steps: split.steps, work: split.work)
        #expect(rows.count == split.steps.count)
        for row in rows { if case .group = row { Issue.record("a short run must not collapse") } }
        // Work without a ledger never groups.
        #expect(ActivityDetail.timelineRows(steps: two.steps, work: nil).count == 3)
    }
}
