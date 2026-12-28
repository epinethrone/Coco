import Foundation
import CryptoKit

// Standalone probe for the PersonalizationWireCore section of
// Hermes/FeedHostProjection.swift (extracted verbatim). Synthetic keys only.

var failures = 0
var passes = 0
func check(_ name: String, _ ok: Bool) {
    if ok { passes += 1 } else { failures += 1; print("FAIL:", name) }
}
func throwsError(_ body: () throws -> Void) -> Error? {
    do { try body(); return nil } catch { return error }
}

let contract = CommandLine.arguments[1]
let crossFile = CommandLine.arguments[2]
let requestOut = CommandLine.arguments[3]
let goldenSync = try! Data(contentsOf: URL(fileURLWithPath: contract + "/golden-sync.json"))
let auxiliary = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: contract + "/golden-auxiliary.json"))) as! [[String: Any]]
let bootstrapBody = try! JSONSerialization.data(withJSONObject: auxiliary.first { $0["kind"] as? String == "bootstrap" }!)
let errorBody = try! JSONSerialization.data(withJSONObject: auxiliary.first { $0["kind"] as? String == "error" }!)

let installationKey = Curve25519.Signing.PrivateKey()
let audience = PersonalizationAudience(enrollmentID: "enroll-a", installationID: "install-a", principalID: "principal-a",
    profileID: "profile-a", scopeID: "scope-a", installationPublicKey: installationKey.publicKey.rawRepresentation)
let nonce = PersonalizationWire.base64url(Data(repeating: 7, count: 32))

func signed(_ body: Data, route: String = "/v1/sync", status: Int = 200, epoch: String = "3", nonce n: String = nonce,
            key: Curve25519.Signing.PrivateKey = installationKey) -> String {
    let transcript = PersonalizationSignature.responseTranscript(route: route, audience: audience, nonce: n,
                                                                 status: status, epoch: epoch, body: body)
    return PersonalizationWire.base64url(try! key.signature(for: transcript))
}

func verify(_ body: Data, signature: String, route: String = "/v1/sync", status: Int = 200, epoch: String = "3",
            cache: String? = "no-store, private", n: String = nonce) throws -> Int64? {
    try PersonalizationSignature.verifyResponse(route: route, audience: audience, nonce: n, status: status,
        cacheControl: cache, epochHeader: epoch, signatureHeader: signature, body: body)
}

// 1. Golden sync: verify, decode, stage, apply.
let goldenSignature = signed(goldenSync)
check("golden signature verifies", (try? verify(goldenSync, signature: goldenSignature)) == 3)
var tampered = goldenSync; tampered[tampered.count - 3] ^= 1
check("tampered body rejected", throwsError { _ = try verify(tampered, signature: goldenSignature) } as? PersonalizationWireError == .transport)
check("wrong nonce rejected", throwsError { _ = try verify(goldenSync, signature: goldenSignature, n: PersonalizationWire.base64url(Data(repeating: 8, count: 32))) } != nil)
check("wrong route rejected", throwsError { _ = try verify(goldenSync, signature: goldenSignature, route: "/v1/bootstrap") } != nil)
check("epoch header tamper rejected", throwsError { _ = try verify(goldenSync, signature: goldenSignature, epoch: "4") } != nil)
check("status tamper rejected", throwsError { _ = try verify(goldenSync, signature: goldenSignature, status: 201) } != nil)
check("missing no-store rejected", throwsError { _ = try verify(goldenSync, signature: goldenSignature, cache: "private") } as? PersonalizationWireError == .invalid)
check("other installation key rejected", throwsError { _ = try verify(goldenSync, signature: signed(goldenSync, key: Curve25519.Signing.PrivateKey())) } != nil)
check("padded signature rejected", throwsError { _ = try verify(goldenSync, signature: goldenSignature + "==") } != nil)

guard case .syncPage(let scope, let data)? = try? PersonalizationEnvelope.decode(goldenSync, status: 200, signedEpoch: 3,
        expected: "sync_page", audience: audience) else { fatalError("golden envelope") }
check("scope epoch", scope.epoch == 3)
let page = try! PersonalizationSyncPage.decode(data)
check("five changes", page.changes.count == 5)
var chain = PersonalizationSyncChain(mode: .delta, base: 0, startedAt: 0)
let released = try! chain.accept(page, byteCount: goldenSync.count, now: 1)
check("one transaction released", released.count == 1 && released[0].count == 5 && chain.finished)
let settings = PersonalizationSettings(id: "settings-a", revision: "r1", enabled: true, feedEnabled: true, ideasEnabled: true, excludedCategories: [])
var projection = PersonalizationProjection(scope: scope, settings: settings)
for t in released { try! projection.apply(t) }
try! projection.finish(at: chain.nextBase)
check("projection contents", projection.posts["post-a"] != nil && projection.editions["edition-a"] != nil &&
      projection.proposals["idea-a"] != nil && projection.committed == 5 && projection.removed.contains("feed_post:post-old"))
check("lease bounded", chain.leaseSeconds == 900)

// Bootstrap + error envelopes.
let bootSig = signed(bootstrapBody, route: "/v1/bootstrap")
check("bootstrap verifies", (try? verify(bootstrapBody, signature: bootSig, route: "/v1/bootstrap")) == 3)
if case .bootstrap(let b)? = try? PersonalizationEnvelope.decode(bootstrapBody, status: 200, signedEpoch: 3, expected: "bootstrap", audience: audience) {
    check("bootstrap fields", b.highWatermark == 5 && b.enabled && b.settings.feedEnabled)
} else { check("bootstrap decodes", false) }
check("bootstrap epoch mismatch rejected", throwsError { _ = try PersonalizationEnvelope.decode(bootstrapBody, status: 200, signedEpoch: 2, expected: "bootstrap", audience: audience) } != nil)
let foreign = PersonalizationAudience(enrollmentID: "enroll-a", installationID: "install-a", principalID: "principal-b",
    profileID: "profile-a", scopeID: "scope-a", installationPublicKey: audience.installationPublicKey)
check("foreign scope rejected", throwsError { _ = try PersonalizationEnvelope.decode(bootstrapBody, status: 200, signedEpoch: 3, expected: "bootstrap", audience: foreign) } != nil)
if case .error(let code, _, _)? = try? PersonalizationEnvelope.decode(errorBody, status: 401, signedEpoch: nil, expected: "bootstrap", audience: audience) {
    check("error envelope", code == "unauthenticated")
} else { check("error envelope decodes", false) }
check("error with 200 rejected", throwsError { _ = try PersonalizationEnvelope.decode(errorBody, status: 200, signedEpoch: nil, expected: "bootstrap", audience: audience) } != nil)
check("kind mismatch rejected", throwsError { _ = try PersonalizationEnvelope.decode(bootstrapBody, status: 200, signedEpoch: 3, expected: "sync_page", audience: audience) } != nil)

// Strict JSON.
func parses(_ s: String) -> Bool { (try? PersonalizationJSONParser.parse(Data(s.utf8))) != nil }
check("duplicate key rejected", !parses(#"{"a":1,"a":2}"#))
check("depth 24 accepted", parses(String(repeating: "[", count: 24) + String(repeating: "]", count: 24)))
check("depth 25 rejected", !parses(String(repeating: "[", count: 25) + String(repeating: "]", count: 25)))
check("lone surrogate rejected", !parses(#"["\ud800"]"#))
check("leading zero rejected", !parses("[01]"))
check("trailing data rejected", !parses("{} {}"))
check("big integer rejected", !parses("[9007199254740992]"))
check("invalid utf8 rejected", (try? PersonalizationJSONParser.parse(Data([0x22, 0xC3, 0x28, 0x22]))) == nil)
check("raw control rejected", !parses("[\"a\u{01}b\"]"))

func mutated(_ edit: (inout [String: Any]) -> Void) -> PersonalizationJSON {
    var object = try! JSONSerialization.jsonObject(with: goldenSync) as! [String: Any]
    var d = object["data"] as! [String: Any]
    edit(&d)
    object["data"] = d
    let body = try! JSONSerialization.data(withJSONObject: object)
    guard case .syncPage(_, let value) = try! PersonalizationEnvelope.decode(body, status: 200, signedEpoch: 3, expected: "sync_page", audience: audience) else { fatalError() }
    return value
}
func changes(_ d: inout [String: Any], _ edit: (inout [[String: Any]]) -> Void) {
    var c = d["changes"] as! [[String: Any]]; edit(&c); d["changes"] = c
}
func entity(_ c: inout [[String: Any]], _ i: Int, _ key: String, _ value: Any) {
    var e = c[i]["entity"] as! [String: Any]; e[key] = value; c[i]["entity"] = e
}

check("bool as integer rejected", throwsError { _ = try PersonalizationSyncPage.decode(mutated { $0["has_more"] = 0 }) } != nil)
let unknown = throwsError { _ = try PersonalizationSyncPage.decode(mutated { d in changes(&d) { $0[1]["entity_kind"] = "html" } }) }
check("unknown entity keeps verified fences", (unknown as? PersonalizationPageFailure)?.fences.map(\.id) == ["post-old"])
check("impossible date rejected", throwsError { _ = try PersonalizationSyncPage.decode(mutated { d in changes(&d) { entity(&$0, 1, "created_at", "2026-02-30T10:00:00.000Z") } }) } != nil)
check("bidi override rejected", throwsError { _ = try PersonalizationSyncPage.decode(mutated { d in changes(&d) { entity(&$0, 1, "title", "a\u{202E}b") } }) } != nil)
check("extra key rejected", throwsError { _ = try PersonalizationSyncPage.decode(mutated { d in changes(&d) { entity(&$0, 1, "html", "x") } }) } != nil)
check("unknown category accepted", (try? PersonalizationSyncPage.decode(mutated { d in changes(&d) { entity(&$0, 1, "category", "brand_new_kind") } })) != nil)
check("diagnostic edition rejected", throwsError { _ = try PersonalizationSyncPage.decode(mutated { d in changes(&d) { entity(&$0, 0, "inference_mode", "deterministic") } }) } != nil)
check("unavailable offer must be blocked", throwsError { _ = try PersonalizationSyncPage.decode(mutated { d in changes(&d) { entity(&$0, 2, "execution_offer", ["mode": "unavailable"]) } }) } != nil)
let readyDiagnostic: [String: Any] = ["sequence": 4, "operation": "upsert", "entity_kind": "generation_status",
    "transaction_id": "transaction-a", "transaction_end_sequence": 5, "entity": ["id": "status-a", "revision": "s1",
    "surface": "feed", "phase": "ready", "run_id": NSNull(), "last_attempt_at": NSNull(), "last_success_at": NSNull(),
    "next_run_at": NSNull(), "retry_at": NSNull(), "reason": "done", "output_class": "diagnostic"]]
check("ready diagnostic status rejected", throwsError { _ = try PersonalizationSyncPage.decode(mutated { d in changes(&d) { $0[3] = readyDiagnostic } }) } != nil)

func chainResult(_ value: PersonalizationJSON, base: Int64 = 0) -> Error? {
    throwsError {
        var c = PersonalizationSyncChain(mode: .delta, base: base, startedAt: 0)
        _ = try c.accept(try PersonalizationSyncPage.decode(value), byteCount: 1, now: 1)
    }
}
check("interleaved transaction rejected", chainResult(mutated { d in changes(&d) { $0[2]["transaction_id"] = "transaction-b" } }) != nil)
check("final page must reach pinned", chainResult(mutated { $0["pinned_watermark"] = 6 }) != nil)
check("base mismatch rejected", chainResult(mutated { _ in }, base: 1) != nil)
check("sequence beyond end rejected", chainResult(mutated { $0["end_watermark"] = 4; $0["complete_watermark"] = 4; $0["pinned_watermark"] = 4 }) != nil)
check("lease after generation required", chainResult(mutated { $0["lease_expires_at"] = "2026-01-01T10:00:00.000Z" }) != nil)

// Two-page transaction is staged, then released only when complete.
let first = mutated { d in
    changes(&d) { $0 = Array($0.prefix(3)) }
    d["end_watermark"] = 3; d["complete_watermark"] = 0; d["has_more"] = true; d["cursor"] = "cursor-1"
}
let second = mutated { d in
    changes(&d) { $0 = Array($0.suffix(2)) }
    d["base_watermark"] = 3
}
var staged = PersonalizationSyncChain(mode: .delta, base: 0, startedAt: 0)
let r1 = try! staged.accept(try! PersonalizationSyncPage.decode(first), byteCount: 1, now: 1)
check("partial transaction staged", r1.isEmpty && !staged.finished && staged.cursor == "cursor-1")
let request = staged.request
check("next request continues chain", request["base_watermark"] as? NSNumber == 3 && request["cursor"] as? String == "cursor-1")
let r2 = try! staged.accept(try! PersonalizationSyncPage.decode(second), byteCount: 1, now: 2)
check("transaction released on completion", r2.count == 1 && r2[0].count == 5 && staged.finished)
let splitComplete = mutated { d in
    changes(&d) { $0 = Array($0.prefix(3)) }
    d["end_watermark"] = 3; d["complete_watermark"] = 2; d["has_more"] = true; d["cursor"] = "cursor-1"
}
check("complete inside open transaction rejected", chainResult(splitComplete) != nil)
var capped = PersonalizationSyncChain(mode: .delta, base: 0, startedAt: 0)
check("delta staging time cap requires reset", throwsError { _ = try capped.accept(try PersonalizationSyncPage.decode(first), byteCount: 1, now: 500) } as? PersonalizationWireError == .resetRequired)

// Tombstones never resurrect in the same epoch; source revocation sweeps.
var p2 = PersonalizationProjection(scope: scope, settings: settings)
for t in released { try! p2.apply(t) }
let revoke = try! PersonalizationTombstone(PersonalizationJSONParser.parse(Data(#"{"entity_kind":"source","id":"source-a","revision":"x","reason":"revoked","removed_at":"2026-01-01T10:00:00.000Z"}"#.utf8)))
p2.hide(revoke)
check("source revocation sweeps posts and ideas", p2.posts.isEmpty && p2.proposals.isEmpty && p2.feedDelta.removedPosts.contains("post-a"))

// Request signing (cross-checked by the host verifier in Python).
let deviceKey = Curve25519.Signing.PrivateKey()
let requestBody = try! PersonalizationEnvelope.requestBody(kind: "sync_request", scope: scope,
    data: ["mode": "delta", "cursor": NSNull(), "base_watermark": NSNumber(value: 5), "limit": NSNumber(value: 50)])
let signedRequest = try! PersonalizationSignature.sign(route: "/v1/sync", body: requestBody, audience: audience,
    issuedAt: Date(), nonce: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), signer: { try deviceKey.signature(for: $0) })
check("seven proof headers", signedRequest.headers.filter { $0.0.hasPrefix("X-Coco-") }.count == 7)
check("stamp format", PersonalizationWire.date(signedRequest.headers.first { $0.0 == "X-Coco-Issued-At" }!.1) != nil)
check("stamp roundtrip", PersonalizationWire.stamp(PersonalizationWire.date("2028-02-29T23:59:59.123Z")!) == "2028-02-29T23:59:59.123Z")
check("bootstrap route only signs known routes", throwsError { _ = try PersonalizationSignature.sign(route: "/v1/other", body: Data(), audience: audience, issuedAt: Date(), nonce: Data(count: 32), signer: { _ in Data(count: 64) }) } != nil)
let out: [String: Any] = ["public_key": PersonalizationWire.base64url(deviceKey.publicKey.rawRepresentation),
    "body": requestBody.base64EncodedString(), "headers": signedRequest.headers.map { [$0.0, $0.1] }]
try! JSONSerialization.data(withJSONObject: out).write(to: URL(fileURLWithPath: requestOut))

// Python-host-signed response for the golden body.
if let cross = try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: crossFile))) as? [String: String],
   cross.isEmpty {
    print("host cross-check skipped (set PY to a Python with cryptography)")
} else if let cross = try? JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: crossFile))) as? [String: String] {
    let hostAudience = PersonalizationAudience(enrollmentID: cross["enrollment"]!, installationID: "install-a",
        principalID: "principal-a", profileID: "profile-a", scopeID: "scope-a",
        installationPublicKey: PersonalizationWire.decodeBase64url(cross["public_key"]!, size: 32)!)
    let epoch = try? PersonalizationSignature.verifyResponse(route: "/v1/sync", audience: hostAudience, nonce: cross["nonce"]!,
        status: 200, cacheControl: cross["cache_control"], epochHeader: cross["epoch"], signatureHeader: cross["signature"], body: goldenSync)
    check("host-signed response verifies in Swift", epoch == 3)
} else { check("cross file present", false) }

// Display lease: continuous clock, bounded by every signed limit.
let t0 = Date(timeIntervalSince1970: 1_800_000_000)
check("lease max 15 min", PersonalizationLease.grant(requestedAt: 100, pageSeconds: 3600, bootstrapExpiry: t0.addingTimeInterval(3600),
                                                     lastGeneratedAt: t0)?.deadline == 1000)
check("lease bounded by page", PersonalizationLease.grant(requestedAt: 100, pageSeconds: 120, bootstrapExpiry: t0.addingTimeInterval(3600),
                                                          lastGeneratedAt: t0)?.deadline == 220)
check("lease bounded by bootstrap expiry", PersonalizationLease.grant(requestedAt: 100, pageSeconds: 900, bootstrapExpiry: t0.addingTimeInterval(60),
                                                                      lastGeneratedAt: t0)?.deadline == 160)
check("expired bootstrap lease grants nothing", PersonalizationLease.grant(requestedAt: 100, pageSeconds: 900,
                                                                           bootstrapExpiry: t0, lastGeneratedAt: t0) == nil)
check("no verified page grants nothing", PersonalizationLease.grant(requestedAt: 100, pageSeconds: 900,
                                                                    bootstrapExpiry: t0.addingTimeInterval(60), lastGeneratedAt: nil) == nil)
let shortLease = PersonalizationLease(deadline: 50)
check("lease current before deadline only", shortLease.current(at: 49.9) && !shortLease.current(at: 50) && shortLease.remaining(at: 70) == 0)
let c1 = PersonalizationLease.continuousNow(); usleep(20_000); let c2 = PersonalizationLease.continuousNow()
check("continuous clock advances", c2 - c1 >= 0.015 && c2 - c1 < 5)
// CLOCK_MONOTONIC_RAW (continuous, counts sleep) never runs behind CLOCK_UPTIME_RAW (stops in sleep).
check("continuous clock not behind uptime clock", PersonalizationLease.continuousNow() + 0.001 >=
      TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9)
// Multi-page chain keeps the shortest signed lease.
var leased = PersonalizationSyncChain(mode: .delta, base: 0, startedAt: 0)
let firstPage = try! PersonalizationSyncPage.decode(first)
let shortened = mutated { d in
    changes(&d) { $0 = Array($0.prefix(3)) }
    d["end_watermark"] = 3; d["complete_watermark"] = 0; d["has_more"] = true; d["cursor"] = "cursor-1"
    d["lease_expires_at"] = PersonalizationWire.stamp(firstPage.generatedAt.addingTimeInterval(120))
}
_ = try! leased.accept(try! PersonalizationSyncPage.decode(shortened), byteCount: 1, now: 1)
_ = try! leased.accept(try! PersonalizationSyncPage.decode(second), byteCount: 1, now: 2)
check("chain keeps shortest page lease", leased.finished && leased.leaseSeconds == 120 && leased.generatedAt != nil)

let admissionBase = URL(string: "https://server.invalid")!
let readRoot = "https://server.invalid/api/plugins/coco-personalization/v1/"
for suffix in ["bootstrap", "sync"] {
    check("dashboard canonical read", PersonalizationSignature.permitsRead(URL(string: readRoot + suffix)!, on: admissionBase))
}
for target in [readRoot + "execute", readRoot + "sync?profile=other", readRoot + "sync#part",
               readRoot + "%73ync", readRoot + "sync/", readRoot + "../sync", "https://server.invalid/api/status",
               readRoot.replacingOccurrences(of: "https:", with: "http:") + "sync",
               readRoot.replacingOccurrences(of: "server.invalid", with: "server.invalid:9443") + "sync",
               readRoot.replacingOccurrences(of: "server.invalid", with: "other.invalid") + "sync",
               readRoot.replacingOccurrences(of: "server.invalid", with: "user@server.invalid") + "sync"] {
    check("dashboard rejects unbound destination", !PersonalizationSignature.permitsRead(URL(string: target)!, on: admissionBase))
}

// Outbound headers: exactly the signed proof, never an outer credential.
check("signed headers pass allowlist", (try? PersonalizationSignature.outboundHeaders(signedRequest.headers)) != nil)
for (name, value) in [("X-Hermes-Session-Token", "secret"), ("Authorization", "Bearer secret"), ("Cookie", "session=secret"),
                      ("X-Hermes-Activation", "secret")] {
    check("outer credential \(name) rejected",
          throwsError { _ = try PersonalizationSignature.outboundHeaders([(name, value)] + signedRequest.headers) } != nil)
}
check("duplicate proof header rejected", throwsError { _ = try PersonalizationSignature.outboundHeaders(
    signedRequest.headers + [("x-coco-nonce", "AAAA")]) } != nil)
check("missing proof header rejected", throwsError { _ = try PersonalizationSignature.outboundHeaders(
    signedRequest.headers.filter { $0.0 != "X-Coco-Signature" }) } != nil)
check("header injection rejected", throwsError { _ = try PersonalizationSignature.outboundHeaders(
    signedRequest.headers.map { $0.0 == "X-Coco-Scope" ? ($0.0, "scope-a\r\nCookie: x") : $0 }) } != nil)
check("content type pinned", throwsError { _ = try PersonalizationSignature.outboundHeaders(
    signedRequest.headers.map { $0.0 == "Content-Type" ? ($0.0, "text/plain") : $0 }) } != nil)

print("passed \(passes), failed \(failures)")
exit(failures == 0 ? 0 : 1)
