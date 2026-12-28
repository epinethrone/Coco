import Testing
@testable import Hermes

@MainActor
@Suite("Profile presence")
struct ProfilePresenceTests {
    @Test("The profile follows the active turn, not its narration")
    func respondingTracksExecution() {
        let h = ChatHarness()
        h.chat.handleEvent(["type": "message.start", "payload": [:]])
        #expect(h.chat.isStreaming)
        for label: String? in [nil, "Thinking", "Reading a file", "is responding", LiveStatus.collectingThoughts, "Stopping"] {
            h.presence.liveStep = label
            #expect(ProfileView.showsResponding(isStreaming: h.chat.isStreaming, state: h.presence.state))
        }
        h.chat.handleEvent(["type": "message.complete", "payload": ["status": "completed", "text": "Done."]])
        #expect(!h.chat.isStreaming)
        #expect(!ProfileView.showsResponding(isStreaming: h.chat.isStreaming, state: .working))
    }

    @Test("Waiting keeps precedence; operation labels do not change responding")
    func otherStatesTakePrecedence() {
        #expect(!ProfileView.showsResponding(isStreaming: true, state: .waiting))
        #expect(ProfileView.showsResponding(isStreaming: true, state: .working))
    }
}

@Suite("Configured command rules")
struct ConfiguredCommandRulesTests {
    @Test("Only explicit, well-formed host lists establish a snapshot")
    func emptyIsNotUnavailable() {
        #expect(ConfiguredCommandRules.parse([:]) == .unavailable)
        #expect(ConfiguredCommandRules.parse(["config": [:]]) == .unavailable)
        #expect(ConfiguredCommandRules.parse(["config": ["command_allowlist": "*"]]) == .unavailable)
        #expect(ConfiguredCommandRules.parse(["config": ["command_allowlist": ["", "valid"]]]) == .unavailable)
        #expect(ConfiguredCommandRules.parse(["config": ["command_allowlist": ["valid", 42] as [Any]]]) == .unavailable)
        #expect(ConfiguredCommandRules.parse(["config": ["command_allowlist": [String]()]]) == .rules([]))
    }

    @Test("Configured patterns remain literal; other configuration is ignored")
    func preservesHostPatterns() {
        let patterns = ["podman *", "script execution via heredoc", "podman *"]
        let reply: [String: Any] = ["config": ["command_allowlist": patterns, "unrelated": "not a rule"]]
        #expect(ConfiguredCommandRules.parse(reply) == .rules(patterns))
    }
}


@Suite("Host command grants")
struct HostCommandGrantInventoryTests {
    private let token = String(repeating: "a", count: 64)

    private func reply(scope: HostCommandGrantScope, rows: [[String: Any]] = []) -> [String: Any] {
        var inventory: [String: Any] = [
            "schema": 1, "revision": token, "grants": rows, "unsupported_count": 0,
            "complete": false, "effective_denial_verified": false
        ]
        if scope == .session {
            inventory["coverage"] = "direct_in_process_session_command_patterns"
        } else {
            inventory["unsaved_live_count"] = 2
        }
        return ["outcome": "listed", scope == .session ? "session_fence" : "profile_fence": token,
                "inventory": inventory, "effective_denial_verified": false]
    }

    @Test("An empty partial inventory is distinct from a missing response")
    func emptyAndUnavailable() {
        #expect(HostCommandGrantInventory.parse([:], scope: .session) == .unavailable)
        #expect(HostCommandGrantInventory.parse(reply(scope: .session), scope: .session) ==
            .listed(grants: [], unsupported: 0, unsaved: nil))
        #expect(HostCommandGrantInventory.parse(reply(scope: .permanent), scope: .permanent) ==
            .listed(grants: [], unsupported: 0, unsaved: 2))
    }

    @Test("Grant scope and identity cannot be inferred")
    func recordsAreScopeChecked() {
        let row: [String: Any] = ["id": token, "label": "Command pattern", "scope": "session", "kind": "command_pattern"]
        let value = reply(scope: .session, rows: [row])
        #expect(HostCommandGrantInventory.parse(value, scope: .session) ==
            .listed(grants: [.init(id: token, label: "Command pattern")], unsupported: 0, unsaved: nil))
        #expect(HostCommandGrantInventory.parse(reply(scope: .permanent, rows: [row]), scope: .permanent) == .unavailable)
        #expect(HostCommandGrantInventory.parse(reply(scope: .session, rows: [row, row]), scope: .session) == .unavailable)
    }

    @Test("Revocation requires a strict boolean capability and validated tokens")
    func capabilityNegotiation() {
        var value = reply(scope: .session)
        #expect(HostCommandGrantSnapshot.parse(value, scope: .session).ticket == nil)
        value["revocation_supported"] = 1
        #expect(HostCommandGrantSnapshot.parse(value, scope: .session).ticket == nil)
        value["revocation_supported"] = false
        #expect(HostCommandGrantSnapshot.parse(value, scope: .session).ticket == nil)
        value["revocation_supported"] = true
        #expect(HostCommandGrantSnapshot.parse(value, scope: .session).ticket ==
            .init(scope: .session, revision: token, fence: token))
        value["session_fence"] = "bad"
        #expect(HostCommandGrantSnapshot.parse(value, scope: .session) == .unavailable)
    }

    @Test("Mutation receipts must prove the selected record was removed")
    func mutationOutcomes() {
        let fresh = String(repeating: "b", count: 64)
        let otherID = String(repeating: "c", count: 64)
        let selected = HostCommandGrantInventory.Grant(id: token, label: "Selected")
        for scope in [HostCommandGrantScope.session, .permanent] {
            let row: [String: Any] = ["id": token, "label": "Selected", "scope": scope.rawValue, "kind": "command_pattern"]
            let other: [String: Any] = ["id": otherID, "label": "Other", "scope": scope.rawValue, "kind": "command_pattern"]
            var value = reply(scope: scope, rows: [row, other])
            value["revocation_supported"] = true
            let before = HostCommandGrantSnapshot.parse(value, scope: scope)
            #expect(before.canRemove(selected, scope: scope))
            let outcome = scope == .session ? "removed_in_session_store" : "removed_in_permanent_store"
            var receipt = reply(scope: scope, rows: [other])
            receipt["outcome"] = outcome
            receipt["session_grants_unchanged"] = true
            func parse(_ response: [String: Any]) -> HostCommandGrantMutationOutcome {
                HostCommandGrantMutationOutcome.parse(response, scope: scope, before: before, selected: selected)
            }
            #expect(parse(receipt) == .unconfirmed)
            var inventory = receipt["inventory"] as! [String: Any]
            inventory["revision"] = fresh
            receipt["inventory"] = inventory
            #expect(parse(receipt) == .removed)
            receipt["effective_denial_verified"] = true
            #expect(parse(receipt) == .unconfirmed)
            receipt["effective_denial_verified"] = false
            let fenceKey = scope == .session ? "session_fence" : "profile_fence"
            receipt[fenceKey] = fresh
            #expect(parse(receipt) == .unconfirmed)
            receipt[fenceKey] = token
            inventory["grants"] = [row, other]
            receipt["inventory"] = inventory
            #expect(parse(receipt) == .unconfirmed)
            inventory["grants"] = [other]
            receipt["inventory"] = inventory
            if scope == .permanent {
                receipt.removeValue(forKey: "session_grants_unchanged")
                #expect(parse(receipt) == .unconfirmed)
            }
            receipt["outcome"] = "conflict"
            #expect(parse(receipt) == .conflict)
        }
    }

    @Test("Identical display labels cannot select an exact grant")
    func ambiguousLabels() {
        let second = String(repeating: "b", count: 64)
        let a: [String: Any] = ["id": token, "label": "Same", "scope": "session", "kind": "command_pattern"]
        let b: [String: Any] = ["id": second, "label": "Same", "scope": "session", "kind": "command_pattern"]
        var value = reply(scope: .session, rows: [a, b])
        value["revocation_supported"] = true
        let snapshot = HostCommandGrantSnapshot.parse(value, scope: .session)
        #expect(snapshot.ticket != nil)
        #expect(!snapshot.canRemove(.init(id: token, label: "Same"), scope: .session))
        #expect(!snapshot.canRemove(.init(id: second, label: "Same"), scope: .session))
    }

    @Test("Malformed or overclaiming snapshots are refused")
    func strictContract() {
        var value = reply(scope: .session)
        value["effective_denial_verified"] = 0
        #expect(HostCommandGrantInventory.parse(value, scope: .session) == .unavailable)
        value = reply(scope: .session)
        value["session_fence"] = "raw"
        #expect(HostCommandGrantInventory.parse(value, scope: .session) == .unavailable)
        value = reply(scope: .session)
        var inventory = value["inventory"] as! [String: Any]
        inventory["complete"] = true
        value["inventory"] = inventory
        #expect(HostCommandGrantInventory.parse(value, scope: .session) == .unavailable)
        inventory["complete"] = false
        inventory["unsupported_count"] = false
        value["inventory"] = inventory
        #expect(HostCommandGrantInventory.parse(value, scope: .session) == .unavailable)
    }
}


@Suite("Permission Space presentation")
struct PermissionSpacePresentationTests {
    @Test("Missing or uncertain outcomes never become successful decisions")
    func uncertainHistory() {
        #expect(PermissionDecisionPresentation(outcome: nil).label == "Decision unconfirmed")
        #expect(PermissionDecisionPresentation(outcome: "  ").tone == .neutral)
        for value in ["Withdrawn", "No longer needed", "Timed out", "Unconfirmed", "Not allowed"] {
            let presentation = PermissionDecisionPresentation(outcome: value)
            #expect(presentation.label == value)
            #expect(presentation.tone == .neutral)
        }
    }

    @Test("Known history labels remain distinct from current grant state")
    func knownDecisionLabels() {
        for value in ["Allowed once", "Allowed for session", "Always allowed", "Answered"] {
            let presentation = PermissionDecisionPresentation(outcome: value)
            #expect(presentation.label == value)
            #expect(presentation.tone == .positive)
        }
        #expect(PermissionDecisionPresentation(outcome: "Denied").tone == .negative)
        #expect(PermissionDecisionPresentation(outcome: "Waiting").tone == .waiting)
    }

    @Test("Icons are derived from supplied target metadata, not request text")
    func contextualIcons() {
        #expect(PermissionTarget.from(params: ["kind": "command"])?.symbol == "terminal")
        #expect(PermissionTarget.from(params: ["kind": "network"])?.symbol == "globe")
        #expect(PermissionTarget.from(params: ["kind": "access", "path": "/tmp/report.txt"])?.symbol == "folder")
        #expect(PermissionTarget.from(params: ["kind": "connector", "service": "other"])?.symbol == "puzzlepiece.extension")
        #expect(PermissionTarget.from(params: ["service": "gmail"])?.brand == "gmail")
        #expect(PermissionTarget.from(params: ["url": "https://github.com/x/y"])?.brand == "github")
        #expect(PermissionTarget.from(params: ["url": "https://github.com.example.invalid"])?.brand == nil)
        #expect(PermissionTarget.from(params: ["text": "Allow GitHub"]) == nil)
    }
}
