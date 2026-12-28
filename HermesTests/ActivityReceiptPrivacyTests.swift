import Foundation
import Testing
@testable import Hermes

/// Result evidence must not turn a tool's private structured receipt into
/// an Activity excerpt. These tests use the same decoder and persistence
/// encoder as the Activity ledger; no writer or display fixture is involved.
@MainActor
@Suite("Activity receipt and result privacy")
struct ActivityReceiptPrivacyTests {
    private let privatePath = "/private/fixture-receipt-only.txt"
    private let privateMessage = "fixture-message-body-keep-out"
    private let privateID = "fixture-delivery-id-keep-out"

    @Test func editReceiptsRetainOnlySafeMetadata() throws {
        for name in ["patch", "write_file"] {
            let receipt: [String: Any] = [
                "success": true, "verified": true, "bytes_written": 42,
                "files_modified": [privatePath], "output": privateMessage
            ]
            let encodedReceipt = String(decoding: try JSONSerialization.data(withJSONObject: receipt), as: UTF8.self)
            for raw in [receipt as Any, encodedReceipt as Any] {
                let result = ActivityWork.Result.decode([
                    "name": name, "result": raw,
                    "result_text": privateMessage, "summary": "Changed " + privatePath
                ])
                #expect(result.confirmedArtwork == .artifact)
                #expect(result.excerpt?.contains("42 bytes") == true)
                #expect(result.hostSummary == nil)
                let stored = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
                #expect(!stored.contains("fixture-receipt-only.txt"))
                #expect(!stored.contains(privateMessage))
                #expect(!stored.contains("files_modified"))
                #expect(try JSONDecoder().decode(ActivityWork.Result.self, from: Data(stored.utf8)).confirmedArtwork == .artifact)
            }
        }
    }

    @Test func personalAndUnknownToolPayloadsNeverBecomeExcerpts() throws {
        let receipt: [String: Any] = [
            "success": true, "message_id": privateID, "recipient": "private@example.com",
            "messages": [["subject": privateMessage]], "files_modified": [privatePath]
        ]
        for name in ["send_message", "mcp__gmail__search_emails", "mcp__calendar__events", "mcp__unknown__patch"] {
            let result = ActivityWork.Result.decode([
                "name": name, "result": receipt, "result_text": privateMessage
            ])
            let stored = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            #expect(!stored.contains(privateID))
            #expect(!stored.contains(privateMessage))
            #expect(!stored.contains("fixture-receipt-only.txt"))
            #expect(!stored.contains("private@example.com"))
            if name == "send_message" { #expect(result.confirmedArtwork == .message) }
            if name == "mcp__unknown__patch" { #expect(result.confirmedArtwork == nil) }
        }
        let plain = ActivityWork.Result.decode([
            "name": "mcp__gmail__search_emails", "result": privateMessage,
            "result_text": privateMessage, "summary": privateMessage
        ])
        #expect(plain.excerpt == nil)
        #expect(plain.hostSummary == nil)
    }

    @Test func restoredLegacyEvidenceAndDerivedCopyArePurgedWithoutLosingHistory() throws {
        let operation = ActivityWork.operation(name: "patch", args: ["path": "Example.swift"])
        var work = ActivityWork(intent: "Update the example")
        work.reduce(.start)
        work.reduce(.callStarted("patch-1", operation.label, operation: operation))
        work.reduce(.callFinished("patch-1", operation.label,
                                  .init(verdict: .succeeded, confirmedArtwork: .artifact,
                                        hostSummary: privateMessage, excerpt: privatePath),
                                  wire: true, operation: operation))
        work.reduce(.ending(.complete, userRow: nil))
        let stepID = work.calls[0].row
        let completion = try #require(StepCopy.key(work.calls[0]))
        work.calls[0].stepCopy = StepCopy(title: "Updated " + privatePath, result: privateMessage, completion: completion)
        work.taskTitle = "Update fixture-receipt-only.txt"
        var semantic = SemanticActivity(provenance: .init(revision: SemanticRevision.of(work),
                                        purpose: .final, execution: work.execution, generatedAt: Date(), usedIntentCues: false))
        semantic.title = work.taskTitle
        semantic.subtitle = privateMessage
        semantic.summary = privatePath
        work.semantic = semantic
        var entry = ProfileActivity(title: "Fixture", summary: "")
        work.project(&entry)
        entry.work = work
        let originalID = entry.id
        let originalDate = entry.date
        var restored = try JSONDecoder().decode([ProfileActivity].self, from: JSONEncoder().encode([entry]))
        #expect(PresenceStore.sanitizePersistedResultEvidence(&restored))
        let clean = try #require(restored.first)
        #expect(clean.id == originalID && clean.date == originalDate)
        #expect(clean.complete && clean.work?.phase == .complete)
        #expect(clean.work?.calls.first?.row == stepID)
        #expect(clean.work?.calls.first?.result?.confirmedArtwork == .artifact)
        #expect(clean.work?.calls.first?.result?.verdict == .succeeded)
        #expect(clean.work?.semantic == nil)
        #expect(clean.work?.calls.first?.stepCopy == nil)
        let encoded = String(decoding: try JSONEncoder().encode(restored), as: UTF8.self)
        #expect(!encoded.contains("fixture-receipt-only.txt"))
        #expect(!encoded.contains(privateMessage))
        #expect(!PresenceStore.sanitizePersistedResultEvidence(&restored))
    }

    @Test func currentReviewedEvidenceSurvivesRestoration() throws {
        let operation = ActivityWork.operation(name: "terminal", args: ["command": "swift test"])
        let receipt = ActivityWork.Result.decode(["name": "terminal", "result": ["exit_code": 0, "output": "3 tests passed"]])
        var work = ActivityWork()
        work.reduce(.start)
        work.reduce(.callStarted("test", operation.label, operation: operation))
        work.reduce(.callFinished("test", operation.label, receipt, wire: true, operation: operation))
        work.reduce(.ending(.complete, userRow: nil))
        var entry = ProfileActivity(title: "Fixture", summary: "")
        work.project(&entry)
        entry.work = work
        var restored = try JSONDecoder().decode([ProfileActivity].self, from: JSONEncoder().encode([entry]))
        #expect(!PresenceStore.sanitizePersistedResultEvidence(&restored))
        #expect(restored.first?.work?.calls.first?.result?.excerpt?.contains("3 tests passed") == true)
    }

    @Test func terminalKeepsExplicitPlainOutputButNotStructuredReceipts() throws {
        let receipt = String(decoding: try JSONSerialization.data(withJSONObject: ["files_modified": [privatePath]]), as: UTF8.self)
        let wrapped = ActivityWork.Result.decode([
            "name": "terminal", "result": ["exit_code": 0, "output": receipt]
        ])
        #expect(wrapped.exitCode == 0)
        #expect(wrapped.excerpt == "Exit code 0. Structured output not kept.")
        #expect(!String(decoding: try JSONEncoder().encode(wrapped), as: UTF8.self).contains("fixture-receipt-only.txt"))

        let plain = ActivityWork.Result.decode([
            "name": "terminal", "result": ["exit_code": 0, "output": "3 tests passed"]
        ])
        #expect(plain.excerpt?.contains("3 tests passed") == true)
        #expect(plain.outputLines == 1)
    }
}

@MainActor
@Suite("Activity detail copy clarity")
struct ActivityDetailCopyClarityTests {
    @Test func repeatedWholeOutcomeIsHiddenOnlyInDetails() {
        #expect(ActivityDetail.repeatsOutcome("Checked the test results", in: "I checked the test results. Three passed."))
        #expect(ActivityDetail.repeatsOutcome("Reviewed the notes.", in: "I reviewed the notes."))
        #expect(!ActivityDetail.repeatsOutcome("Email sent", in: "I did not send the email."))
        #expect(!ActivityDetail.repeatsOutcome("Two tests failed", in: "I ran the tests. Two tests passed."))
        #expect(!ActivityDetail.repeatsOutcome("Checked 3.5 GB", in: "I checked 3 GB."))
        #expect(!ActivityDetail.repeatsOutcome("Delivery remains unconfirmed", in: "I prepared the email."))
    }
}
