import Testing
import Foundation
@testable import Hermes

@Suite("Internal reply delivery projection")
struct SilenceProjectionTests {
    @Test("Control tokens never become replies")
    func wholeMarkers() {
        let markers = ["[SILENT]", "silent", "NO_REPLY", "No Reply", "[静默]", "沉默",
                       "[审核]", "审核", "[ SILENT ]", "[\u{200B}SILENT]", "[SLENT]",
                       "[SLIENT]", "[SIL", "[", "**[SILENT]**", "\u{0060}[SILENT]\u{0060}",
                       "\u{0060}\u{0060}\u{0060}text\n[SILENT]\n\u{0060}\u{0060}\u{0060}"]
        for marker in markers {
            #expect(SilenceProjection.final(marker) == nil)
            #expect(SilenceProjection.final(marker, origin: .interactive) == nil)
        }
    }

    @Test("Background diagnostic with a control instruction is not delivered")
    func autonomousBoundaries() {
        #expect(SilenceProjection.final("The event is already over.\n\n[SILENT]") == nil)
        #expect(SilenceProjection.final("[SILENT] Nothing changed.", origin: .autonomous) == nil)
        #expect(SilenceProjection.final("\u{0060}[SILENT]\u{0060} Nothing changed.") == nil)
        #expect(SilenceProjection.final("NO_REPLY\nNo new results.") == nil)
        #expect(SilenceProjection.final("Your report is ready.", origin: .autonomous) == "Your report is ready.")
    }

    @Test("An interactive reply keeps real answer text but not a closing marker")
    func interactiveAnswer() {
        #expect(SilenceProjection.final("The report is ready.\n\n[SILENT]", origin: .interactive) == "The report is ready.")
        #expect(SilenceProjection.final("Use [SILENT] to suppress delivery.") == "Use [SILENT] to suppress delivery.")
        #expect(SilenceProjection.final("No problem.") == "No problem.")
        #expect(SilenceProjection.final("[URGENT]") == "[URGENT]")
        #expect(SilenceProjection.final("[SILVER]") == "[SILVER]")
        #expect(SilenceProjection.final("[SILENT](https://example.com)") == "[SILENT](https://example.com)")
    }

    @Test("Every fragment of the control marker is held during streaming")
    func streaming() {
        for value in ["[", "[S", "[SI", "[SIL", "[SILE", "[SILEN", "[SILENT", "[SILENT]", "NO", "NO_RE", "NO_REPLY"] {
            #expect(SilenceProjection.preview(value, origin: .interactive).isEmpty)
            #expect(SilenceProjection.preview("Ready.\n\n" + value, origin: .interactive) == "Ready.")
        }
        #expect(SilenceProjection.preview("No problem.", origin: .interactive) == "No problem.")
        #expect(SilenceProjection.preview("Ready.\n[SILENT]\nNO_RE", origin: .interactive) == "Ready.")
        #expect(SilenceProjection.preview("The event is already over.", origin: .unknown).isEmpty)
        #expect(SilenceProjection.preview("The event is already over.", origin: .autonomous).isEmpty)
    }

    @Test("A terminal silence instruction wins over previously streamed words")
    func terminalVeto() {
        var ledger = TurnLedger()
        _ = ledger.admit(delta: [:], text: "Internal diagnostic.")
        #expect(ledger.resolve(final: "[SILENT]", live: "Internal diagnostic.") == .nothing)
        #expect(ledger.resolve(final: "Internal diagnostic.\n[SILENT]", live: "") == .nothing)
        ledger.markInteractive()
        #expect(ledger.resolve(final: "Answer.\n[SILENT]", live: "") == .show("Answer."))
    }

    @Test("Structured internal origins take precedence")
    func originMetadata() {
        #expect(SilenceProjection.origin(from: ["display_kind": "internal_notification", "reply_expected": true]) == .autonomous)
        #expect(SilenceProjection.origin(from: ["display_metadata": ["reply_expected": false]]) == .autonomous)
        #expect(SilenceProjection.origin(from: ["reply_expected": true]) == .interactive)
    }

    @Test("Host reload retains human messages and drops machinery replies")
    @MainActor func transcript() {
        let rows: [[String: Any]] = [
            ["role": "user", "content": "[SILENT]"],
            ["role": "assistant", "content": "Here is the answer.\nNO_REPLY"],
            ["role": "user", "display_kind": "internal_notification", "content": "Wake"],
            ["role": "assistant", "content": "The event has passed.\n[SILENT]"],
            ["role": "assistant", "content": "[SILENT]"],
            ["role": "assistant", "content": "A useful new result."],
            ["role": "assistant", "content": "secret", "display_content": ""],
            ["role": "assistant", "content": "hidden", "display_kind": "hidden"]
        ]
        #expect(HermesChat.transcript(from: rows).map(\.text) == ["[SILENT]", "Here is the answer.", "A useful new result."])
    }

    @Test("Old device caches no longer display the leaked assistant bubbles")
    func cachedRows() {
        let original = [
            ChatMessage(isUser: true, text: "[SILENT]"),
            ChatMessage(isUser: false, text: "Real answer.\n[SILENT]"),
            ChatMessage(isUser: false, text: "The scheduled check found nothing.\n[SILENT]"),
            ChatMessage(isUser: false, text: "[SILENT]"),
            ChatMessage(isUser: false, text: "Another real answer.")
        ]
        let rows = ConversationCache.deliveryRows(original)
        #expect(rows.map(\.text) == ["[SILENT]", "Real answer.", "Another real answer."])
        #expect(rows.map(\.id) == [original[0].id, original[1].id, original[4].id])
    }
}
