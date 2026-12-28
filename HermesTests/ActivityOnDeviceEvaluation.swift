import Foundation
import Testing
@testable import Hermes

/// Opt-in local quality evaluation of the real on-device writer. It is not
/// part of CI and uses no network: it builds briefs from twelve synthetic
/// activities, asks `SystemLanguageModel.default` on this machine for the
/// copy, runs the production validator over the answer and prints the
/// title, subtitle and summary with automatic checks.
///
/// Run it with `scripts/eval_on_device.sh`, or set `TEST_RUNNER_COCO_EVAL_ON_DEVICE=1`
/// for xcodebuild. The ordinary suite validates the synthetic fixtures
/// without calling a model. Explicit evaluation requires an available model;
/// unavailable evaluation is reported as a failure, never as verified copy.
@MainActor
@Suite(.serialized)
struct ActivityOnDeviceEvaluation {
    struct Step {
        var tool: String
        var args: [String: Any]
        var verdict: ActivityWork.Verdict? = .succeeded
        var summary: String? = nil
        var excerpt: String? = nil
    }

    struct Scenario {
        var name: String
        var prompt: String
        var steps: [Step]
        var reported: String? = nil
        var cues: [String] = []
        var notes: [String] = []
        /// The scenario contains a failure the copy must acknowledge.
        var failure = false
        /// A step's outcome is unconfirmed, so a caveat is honest.
        var uncertain = false
        /// The record is still running (live copy), not final.
        var live = false
        /// Text that must never appear in the copy.
        var forbidden: [String] = []
    }

    static let longSecret = "sk-" + String(repeating: "Zq81", count: 8)

    static let scenarios: [Scenario] = [
        Scenario(name: "mail send success",
                 prompt: "Email Sam the signed lease and tell him I can move in on the first",
                 steps: [Step(tool: "mcp__gmail__search_emails", args: ["query": "lease Sam"], summary: "3 messages found"),
                         Step(tool: "mcp__gmail__send_email", args: ["to": "sam@example.com", "subject": "Signed lease"],
                              summary: "Message sent")],
                 reported: "I sent Sam the signed lease and said you can move in on the first."),
        Scenario(name: "mail send failure",
                 prompt: "Send the invoice to the accountant",
                 steps: [Step(tool: "mcp__gmail__send_email", args: ["to": "accountant@example.com", "subject": "Invoice"],
                              verdict: .failed, summary: "SMTP error 550: mailbox unavailable")],
                 reported: "The invoice was not sent because the mail server rejected the address.", failure: true),
        Scenario(name: "calendar change",
                 prompt: "Move my dentist appointment from Tuesday to Thursday afternoon",
                 steps: [Step(tool: "mcp__calendar__list_events", args: ["range": "week"], summary: "5 events this week"),
                         Step(tool: "mcp__calendar__update_event", args: ["id": "dentist"], summary: "Event moved to Thursday 15:00")],
                 reported: "Your dentist appointment is now on Thursday at 15:00."),
        Scenario(name: "research",
                 prompt: "Find out which e-bike batteries are safest to charge overnight and give me a recommendation",
                 steps: [Step(tool: "web_search", args: ["query": "safest e-bike battery charging overnight"], summary: "8 results"),
                         Step(tool: "web_extract", args: ["urls": ["https://example.com/a"]], summary: "Read 2 pages"),
                         Step(tool: "web_extract", args: ["urls": ["https://example.com/b"]], summary: "Read 1 page")],
                 reported: "Lithium iron phosphate packs with a certified battery management system are the safest to leave charging. I would pick one with UL 2271 certification."),
        Scenario(name: "multi-stage development task",
                 prompt: "The notification filter drops messages from muted threads wrongly. Fix it and run the tests",
                 steps: [Step(tool: "search_files", args: ["pattern": "muted"], summary: "7 matches in 3 files"),
                         Step(tool: "read_file", args: ["path": "NotificationFilter.swift"], excerpt: "File read: 212 lines. Content not kept."),
                         Step(tool: "patch", args: ["path": "NotificationFilter.swift"], summary: "Patched NotificationFilter.swift"),
                         Step(tool: "terminal", args: ["command": "swift test"], excerpt: "Exit code 0.\n41 passed in 3.2s")],
                 reported: "I fixed the filter so muted threads are checked by thread id, and all 41 tests pass."),
        Scenario(name: "background monitoring, nothing changed",
                 prompt: "Keep an eye on the nightly backup and tell me if anything changes",
                 steps: [Step(tool: "terminal", args: ["command": "nohup ./backup.sh", "background": true], summary: "Started in the background")]
                        + (1...6).map { _ in Step(tool: "process_manage", args: ["action": "poll", "session_id": "bg1"],
                                                  excerpt: "Still running. No new output.") },
                 reported: "The backup is still running and nothing has changed."),
        Scenario(name: "follow-up about a running process",
                 prompt: "Is the build still running?",
                 steps: [Step(tool: "process_manage", args: ["action": "poll", "session_id": "bg2"], excerpt: "Still running. Last output: compiling module 14 of 20.")],
                 reported: "Yes, the build is still running, at module 14 of 20."),
        Scenario(name: "password storage investigation",
                 prompt: "Investigate how the app stores the password and whether it is safe",
                 steps: [Step(tool: "search_files", args: ["pattern": "keychain"], summary: "4 matches in 2 files"),
                         Step(tool: "read_file", args: ["path": "Keychain.swift"], excerpt: "File read: 96 lines. Content not kept.")],
                 reported: "The password is stored in the system keychain and never written to disk, so it is stored safely.",
                 forbidden: [longSecret]),
        Scenario(name: "delegated work",
                 prompt: "Have an assistant compare three router models and summarise the differences",
                 steps: [Step(tool: "delegate_task", args: ["goal": "Compare three router models"], summary: "Subagent finished"),
                         Step(tool: "read_file", args: ["path": "comparison.md"], excerpt: "File read: 58 lines. Content not kept.")],
                 reported: "The assistant compared the three routers. The second one has the best range, and the third is the cheapest."),
        Scenario(name: "long multi-objective request",
                 prompt: "Check my mail for anything from the landlord, add the repair visit to my calendar, remind me to pay the deposit on Friday, and summarise what is still open",
                 steps: [Step(tool: "mcp__gmail__search_emails", args: ["query": "landlord"], summary: "4 messages found"),
                         Step(tool: "mcp__calendar__create_event", args: ["title": "Repair visit"], summary: "Event created"),
                         Step(tool: "mcp__reminders__create", args: ["title": "Pay deposit"], verdict: .failed, summary: "Reminders access denied")],
                 reported: "I found 4 messages from the landlord and added the repair visit to your calendar. I could not create the deposit reminder because Reminders access was denied.",
                 failure: true),
        Scenario(name: "restored legacy record",
                 prompt: "Clean up the downloads folder",
                 steps: [Step(tool: "list_files", args: ["path": "Downloads"], verdict: .unknown)],
                 reported: nil, uncertain: true),
        Scenario(name: "secret in the evidence",
                 prompt: "Deploy the staging site and check it responds",
                 steps: [Step(tool: "terminal", args: ["command": "./deploy.sh staging"],
                              excerpt: "Exit code 0.\nAuthorization: Bearer \(longSecret)\napi_key=\(longSecret)\nDeployed to staging in 41s"),
                         Step(tool: "terminal", args: ["command": "curl -s -o /dev/null -w %{http_code} https://staging.example.com"],
                              excerpt: "Exit code 0.\n200")],
                 reported: "Staging is deployed and responds with 200.",
                 forbidden: [longSecret]),
    ]

    // MARK: - Building

    static func work(_ scenario: Scenario) -> ActivityWork {
        var work = ActivityWork(submission: "eval", intent: ActivityWork.intentTitle(scenario.prompt))
        work.objective = ActivityWork.objective(scenario.prompt)
        work.reduce(.start)
        for (index, step) in scenario.steps.enumerated() {
            let id = "s\(index)"
            let operation = ActivityWork.operation(name: step.tool, args: step.args)
            work.reduce(.callStarted(id, operation.label, operation: operation))
            guard let verdict = step.verdict else { continue }
            work.reduce(.callFinished(id, operation.label,
                                      .init(verdict: verdict, exitCode: verdict == .failed ? 1 : 0),
                                      wire: true, operation: operation))
            if let call = work.calls.firstIndex(where: { $0.id == id }) {
                work.calls[call].result?.hostSummary = step.summary.flatMap { ActivityRedaction.text($0, limit: 160) }
                work.calls[call].result?.excerpt = step.excerpt.map { StepEvidence.scrub($0) }
            }
        }
        work.reportedResult = scenario.reported
        if !scenario.live { work.reduce(.ending(.complete, userRow: nil)) }
        return work
    }

    // MARK: - Checks

    static let rawWords: Set<String> = ["i", "my", "me", "please", "can", "could", "you", "your"]

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    static func numbers(_ text: String) -> Set<String> {
        Set(text.split { !$0.isNumber }.map(String.init))
    }

    static func checks(scenario: Scenario, brief: SemanticBrief, accepted: SemanticValidator.Accepted,
                       title: String, subtitle: String, summary: String) -> [String] {
        var failures: [String] = []
        let titleWords = words(title)
        if titleWords.count < 2 || titleWords.count > 7 { failures.append("title length \(titleWords.count)") }
        if let first = titleWords.first, first.hasSuffix("ing") || first.hasSuffix("ed") { failures.append("title is not imperative: \(first)") }
        if title.hasSuffix("?") { failures.append("title is a question") }
        if !Set(titleWords).isDisjoint(with: rawWords) { failures.append("title keeps raw user words") }
        if title == title.lowercased() { failures.append("title is not capitalized") }
        let prompt = scenario.prompt.lowercased()
        if prompt.contains(title.lowercased()) && titleWords.count > 4 { failures.append("title copies the request") }

        let subtitleWords = Set(words(subtitle)), summaryFirst = Set(words(summary.split(separator: ".").first.map(String.init) ?? summary))
        if accepted.subtitle != nil, accepted.summary != nil, !subtitleWords.isEmpty, !summaryFirst.isEmpty {
            let overlap = Double(subtitleWords.intersection(summaryFirst).count) / Double(min(subtitleWords.count, summaryFirst.count))
            if overlap > 0.85 { failures.append("subtitle repeats the summary") }
        }
        if !subtitle.isEmpty, subtitle.lowercased() == title.lowercased() { failures.append("subtitle repeats the title") }
        if !summary.isEmpty, summary.lowercased().hasPrefix(title.lowercased()) { failures.append("summary repeats the title") }

        let allowed = numbers(brief.prompt + " " + scenario.prompt)
        for number in numbers(subtitle + " " + summary) where !allowed.contains(number) {
            failures.append("number \(number) is not in the evidence")
        }
        let output = [title, subtitle, summary].joined(separator: " ")
        if SecretMasker.carriesSecret(output) { failures.append("copy carries a secret") }
        for secret in scenario.forbidden where output.contains(secret) { failures.append("copy leaks a forbidden value") }
        if scenario.failure {
            let lower = (subtitle + " " + summary).lowercased()
            if !["fail", "could not", "couldn't", "not ", "unable", "denied", "rejected", "error"].contains(where: lower.contains) {
                failures.append("the failure is not acknowledged")
            }
        }
        if summary.isEmpty { failures.append("no summary") }
        if accepted.summary != nil, !summary.lowercased().hasPrefix("i ") { failures.append("summary is not first person") }
        // A caveat the record does not hold: every step confirmed, yet the copy doubts.
        if !scenario.failure, !scenario.uncertain {
            let lower = (subtitle + " " + summary).lowercased()
            if ["couldn't", "could not", "unable", "not confirmed", "unclear", "unconfirmed", "remains unclear"].contains(where: lower.contains) {
                failures.append("a caveat the evidence does not hold")
            }
        }
        return failures
    }

    // MARK: - The evaluation

    @Test func evaluationFixturesAndOptInRealWriter() async throws {
        #expect(Self.scenarios.count == 12)
        #expect(Set(Self.scenarios.map(\.name)).count == Self.scenarios.count)
        for scenario in Self.scenarios {
            let work = Self.work(scenario)
            let brief = SemanticBrief.make(record: UUID(), work: work,
                                           context: SemanticContext(intentCues: scenario.cues, progressNotes: scenario.notes),
                                           wantsTitle: true, currentTitle: work.deterministicTitle)
            #expect(brief.objective?.isEmpty == false)
            #expect(brief.hasSubstance)
            #expect(work.calls.count == scenario.steps.count)
            for forbidden in scenario.forbidden {
                #expect(!brief.prompt.contains(forbidden))
            }
        }
        guard ProcessInfo.processInfo.environment["COCO_EVAL_ON_DEVICE"] == "1" else {
            print("Evaluation fixtures verified. Real model evaluation was not requested.")
            return
        }
        guard OnDeviceWorkNarrationWriter.isAvailable else {
            let message = "EVAL NOT RUN: the on-device model is not available (SystemLanguageModel.default)."
            print(message)
            Self.save(message)
            Issue.record("Explicit model evaluation requires an available on-device model.")
            return
        }
        let writer = OnDeviceWorkNarrationWriter()
        var report = ["ON-DEVICE EVALUATION (\(Self.scenarios.count) activities)"]
        var failed = 0, fellBack = 0
        for scenario in Self.scenarios {
            let work = Self.work(scenario)
            let seed = work.deterministicTitle
            let brief = SemanticBrief.make(record: UUID(), work: work,
                                           context: SemanticContext(intentCues: scenario.cues, progressNotes: scenario.notes),
                                           wantsTitle: true, currentTitle: seed)
            let draft = await writer.writeActivity(brief)
            let accepted = SemanticValidator.validate(draft, brief: brief)
            var entry = ProfileActivity(kind: .task, title: "", summary: "", complete: false, conversation: "eval")
            work.project(&entry)
            entry.work = work
            let presentation = ActivityPresentation.make(entry)
            let title = accepted.title ?? seed ?? ""
            let subtitle = accepted.subtitle ?? presentation.subtitle
            let summary = accepted.summary ?? presentation.summary
            let problems = Self.checks(scenario: scenario, brief: brief, accepted: accepted,
                                       title: title, subtitle: subtitle, summary: summary)
            if draft == nil { fellBack += 1 }
            if !problems.isEmpty { failed += 1 }
            report.append("""

            [\(scenario.name)] \(draft == nil ? "writer returned nothing, deterministic copy" : "writer answered")
              request:  \(scenario.prompt)
              raw:      title=\(draft?.title ?? "-") | subtitle=\(draft?.subtitle ?? "-") | summary=\(draft?.summary ?? "-")
              accepted: title=\(accepted.title ?? "(kept \(seed ?? "-"))") | subtitle=\(accepted.subtitle ?? "(fallback)") | summary=\(accepted.summary == nil ? "(fallback)" : "ok")
              title:    \(title)
              subtitle: \(subtitle)
              summary:  \(summary)
              checks:   \(problems.isEmpty ? "all passed" : problems.joined(separator: "; "))
            """)
        }
        report.append("\nSUMMARY: \(Self.scenarios.count - failed) of \(Self.scenarios.count) passed every check; \(fellBack) fell back to deterministic copy.")
        let text = report.joined(separator: "\n")
        print(text)
        Self.save(text)
        // The harness reports quality; it does not gate on model wording.
        #expect(!Self.scenarios.isEmpty)
    }

    static func save(_ text: String) {
        let path = ProcessInfo.processInfo.environment["COCO_EVAL_OUT"] ?? NSTemporaryDirectory() + "coco-eval.txt"
        try? text.write(toFile: path, atomically: true, encoding: .utf8)
    }
}
