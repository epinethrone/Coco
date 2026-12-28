import Foundation
import Testing
import UIKit
@testable import Hermes

@Suite("Connector sign-in")
struct ConnectorLinkTests {
    private func operation(_ seq: Int, _ state: String, url: String? = nil, id: String = "op",
                           settled: Bool = false, kind: String = "connector") -> ConnectorOperation? {
        var row: [String: Any] = ["name": "linear", "kind": kind, "state": state]
        if let url { row["connect_url"] = url }
        return ConnectorOperation(["op_id": id, "seq": seq, "settled": settled, "targets": [row]])
    }

    @Test func connectIsOwnedByTheAccountAndNeverByAChat() {
        let sent = ConnectorRequest.connect(slug: "linear", repairing: nil).parameters(profile: "default")
        #expect((sent["owner"] as? [String: String]) == ["type": "account"])
        #expect((sent["connectors"] as? [String]) == ["linear"])
        #expect(sent["reconnect"] == nil && sent["connection_id"] == nil)
        let repair = ConnectorRequest.connect(slug: "linear", repairing: "c1").parameters(profile: "work")
        #expect(repair["reconnect"] as? Bool == true)
        #expect(repair["connection_id"] as? String == "c1")
        #expect(repair["profile"] as? String == "work")
    }

    @Test func connectWaitsLongerThanTheHostPreparesALink() {
        #expect(ConnectorRequest.connect(slug: "linear", repairing: nil).timeout > 31)
    }

    @Test func anOlderFrameMovesNothing() throws {
        let done = try #require(operation(3, "connected"))
        let late = try #require(operation(2, "initiated"))
        #expect(done.merging(late).target("linear")?.state == .connected)
        let other = try #require(operation(9, "failed", id: "other"))
        #expect(done.merging(other) == done)
    }

    @Test func aFrameWithoutALinkKeepsTheOneAlreadyHeld() throws {
        let first = try #require(operation(1, "initiated", url: "https://portal.example.com/a"))
        let next = try #require(operation(2, "initiated"))
        #expect(first.merging(next).target("linear")?.url?.host == "portal.example.com")
    }

    @Test func aSettledRequestStaysSettled() throws {
        let settled = try #require(operation(2, "connected", settled: true))
        let again = try #require(operation(2, "connected"))
        #expect(settled.merging(again).settled)
    }

    @Test func onlyOrdinarySecurePagesOpen() {
        #expect(ConnectorOperation.signInURL("https://portal.example.com/x") != nil)
        for bad in ["http://portal.example.com", "javascript:alert(1)", "hermes://x", "https://", "https://u:p@example.com",
                    "https://example.com/" + String(repeating: "a", count: 4096)] {
            #expect(ConnectorOperation.signInURL(bad) == nil)
        }
    }

    @Test func malformedRepliesAreNotRequests() {
        #expect(ConnectorOperation([:]) == nil)
        #expect(ConnectorOperation(["op_id": "", "seq": 1, "targets": [[String: Any]]()]) == nil)
        #expect(operation(1, "surprise")?.targets.isEmpty == true)
    }

    @Test func unfinishedAndReplacedAccountsAreHidden() {
        func account(_ status: String, disabled: Bool = false, alias: String? = nil) -> ConnectorAccount? {
            var row: [String: Any] = ["connection_id": "c", "connector": "linear", "status": status,
                                      "label": "linear_abc-def", "disabled": disabled]
            if let alias { row["alias"] = alias }
            return ConnectorAccount(row)
        }
        #expect(account("active")?.isShown == true)
        #expect(account("pending")?.isShown == false)
        #expect(account("active", disabled: true)?.isShown == false)
        #expect(account("expired")?.needsReconnect == true)
        #expect(account("active")?.needsReconnect == false)
        #expect(account("active")?.label == "")
        #expect(account("active", alias: "Work")?.label == "Work")
        #expect(account("unheard-of") == nil)
    }

    @Test func aClosedWindowGetsOnlyAMoment() {
        let start = Date(timeIntervalSince1970: 0)
        var closed = ConnectorPatience(now: start)
        #expect(!closed.isOver(now: start.addingTimeInterval(599)))
        closed.windowClosed(.dismissed, now: start.addingTimeInterval(10))
        #expect(closed.isOver(now: start.addingTimeInterval(16)))
        var returned = ConnectorPatience(now: start)
        returned.windowClosed(.returned, now: start.addingTimeInterval(10))
        #expect(!returned.isOver(now: start.addingTimeInterval(39)))
        #expect(returned.isOver(now: start.addingTimeInterval(40)))
    }

    @Test func refusalsReadAsPlainWords() {
        let raw = HermesRPCError(code: 4001, message: "not_found: tool_gateway", data: ["reason": "NEEDS_NOUS_AUTH"])
        #expect(ConnectorProblem.text(raw).contains("Sign in to Nous"))
        let unknown = HermesRPCError(code: 5034, message: "secret internal words", data: nil)
        #expect(!ConnectorProblem.text(unknown).contains("internal"))
    }

    @Test func identifiersCannotCarryAnythingElse() {
        #expect(ConnectorRequest.isSlug("cloudflare_mcp"))
        for bad in ["", "Gmail", "a/b", "a b", "../x", "_x"] { #expect(!ConnectorRequest.isSlug(bad)) }
    }

    @Test @MainActor func onlyOpenAccountSignInsAreOffered() throws {
        #expect(HermesChat.isOpenOffer(try #require(operation(1, "initiated"))))
        #expect(!HermesChat.isOpenOffer(try #require(operation(1, "connected"))))
        #expect(!HermesChat.isOpenOffer(try #require(operation(1, "initiated", settled: true))))
        #expect(!HermesChat.isOpenOffer(try #require(operation(1, "pending", kind: "mcp"))))
    }
}

@Suite("Brand icons")
struct BrandIconTests {
    @Test func everyListedBrandHasArtwork() {
        for name in BrandIcon.bundled { #expect(UIImage(named: "brand_" + name) != nil, "\(name)") }
        for name in BrandIcon.devices { #expect(UIImage(named: "brand_apple_" + name) != nil, "\(name)") }
    }

    @Test func namesMatchWholeOrNotAtAll() {
        #expect(BrandIcon.asset(for: "Google Calendar") == "brand_googlecalendar")
        #expect(BrandIcon.asset(for: "cloudflare_mcp") == "brand_cloudflare")
        #expect(BrandIcon.asset(for: "BlueBubbles") == "brand_imessage")
        for lookalike in ["gmail.example.com", "notgmail", "Slack notes", "", "mail"] {
            #expect(BrandIcon.asset(for: lookalike) == nil)
        }
        #expect(BrandIcon.deviceAsset(for: "Mail") == "brand_apple_mail")
        #expect(BrandIcon.deviceAsset(for: "Gmail") == nil)
    }
}
