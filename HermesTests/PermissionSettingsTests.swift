import Foundation
import Testing
@testable import Hermes

@Suite("Hermes approval settings")
struct HermesApprovalSettingsTests {
    private func parse(_ approvals: [String: Any], _ extra: [String: Any] = [:]) -> HermesApprovalSettings? {
        HermesApprovalSettings.parse(["approvals": approvals].merging(extra) { $1 })
    }

    @Test func modesReadTheWayHermesReadsThem() {
        #expect(parse(["mode": "manual"])?.mode == .manual)
        #expect(parse(["mode": " Smart "])?.mode == .smart)
        #expect(parse(["mode": "off"])?.mode == .off)
        // An unquoted off in the file arrives as false.
        #expect(parse(["mode": false])?.mode == .off)
        #expect(parse(["mode": true])?.mode == .manual)
        #expect(parse(["mode": "auto"])?.mode == .manual)
        #expect(parse([:])?.mode == .manual)
    }

    @Test func unattendedWorkIsRefusedUnlessClearlyAllowed() {
        #expect(parse(["cron_mode": "approve"])?.scheduledAllowed == true)
        for value in ["deny", "", "maybe", false, true] as [Any] {
            #expect(parse(["cron_mode": value, "unattended_mode": value])?.scheduledAllowed == false)
            #expect(parse(["cron_mode": value, "unattended_mode": value])?.unattendedAllowed == false)
        }
    }

    @Test func unreadableRulesAreNeverShownAsEmpty() {
        #expect(HermesApprovalSettings.parse([String]()) == nil)
        #expect(parse(["deny": "rm *"]) == nil)
        #expect(parse(["deny": ["rm *", 4] as [Any]]) == nil)
        #expect(parse([:], ["command_allowlist": ["a": 1]]) == nil)
        #expect(parse([:], ["security": ["website_blocklist": "x"]]) == nil)
        #expect(parse([:])?.denied == [])
    }

    @Test func onlyChangedValuesAreSent() throws {
        let old = try #require(parse(["mode": "off", "deny": ["a", "b"]], ["command_allowlist": ["c"]]))
        #expect(old.patch(from: old).isEmpty)
        var new = old
        new.mode = .smart
        #expect(NSDictionary(dictionary: new.patch(from: old)) == ["approvals": ["mode": "smart"]])
        new = old
        new.denied = ["b"]; new.sites = ["example.com"]; new.sitesBlocked = true
        #expect(NSDictionary(dictionary: new.patch(from: old)) == [
            "approvals": ["deny": ["b"]],
            "security": ["website_blocklist": ["enabled": true, "domains": ["example.com"]] as [String: Any]]
        ])
        new = old
        new.allowed = []
        #expect(NSDictionary(dictionary: new.patch(from: old)) == ["command_allowlist": [String]()])
    }

    @Test func typedRulesAreCleanedOrRefused() {
        #expect(HermesApprovalSettings.site(" https://www.Example.com/a?b ") == "example.com")
        #expect(HermesApprovalSettings.site("*.example.co.uk") == "*.example.co.uk")
        for bad in ["", "localhost", "*", "*.com.", "a b.com", "-a.com"] { #expect(HermesApprovalSettings.site(bad) == nil) }
        #expect(HermesApprovalSettings.command(" git push --force* ") == "git push --force*")
        for bad in ["", "*", " ** ", "a\nb"] { #expect(HermesApprovalSettings.command(bad) == nil) }
    }
}

@Suite("Provider keys and icons")
struct ProviderKeyPresentationTests {
    private func key(_ id: String, _ slug: String, _ isSet: Bool = false) -> CocoProviderKey {
        CocoProviderKey(id: id, provider: slug, isSet: isSet, slug: slug)
    }

    @Test func eachProviderIsOfferedOnce() {
        let keys = [key("ANTHROPIC_TOKEN", "anthropic"), key("ANTHROPIC_API_KEY", "anthropic"),
                    key("GLM_API_KEY", "zai", true), key("ZAI_API_KEY", "zai"), key("HF_TOKEN", "huggingface")]
        #expect(CocoProviderKey.offered(keys).map(\.id) == ["ANTHROPIC_API_KEY", "HF_TOKEN"])
    }

    @Test func providersUseTheirOwnMark() {
        #expect(BrandIcon.provider("zai") == "brand_zai")
        #expect(BrandIcon.provider("openai-codex") == "brand_openai")
        #expect(BrandIcon.provider("something-new", "Something New") == nil)
        #expect(BrandIcon.provider(nil) == nil)
        // Provider shorthand must not leak into service names.
        #expect(BrandIcon.asset(for: "router") == nil)
    }

    @Test func skillsOnlyClaimABrandTheyName() {
        #expect(BrandIcon.skillAsset(for: "github-pr-merge-watch") == "brand_github")
        #expect(BrandIcon.skillAsset(for: "money-check") == nil)
        #expect(BrandIcon.skillAsset(for: "line-editing") == nil)
        #expect(BrandIcon.skillSymbol(for: "money-check", category: nil) == "creditcard")
        #expect(BrandIcon.skillSymbol(for: "zzz", category: nil) == "puzzlepiece.extension")
    }
}
