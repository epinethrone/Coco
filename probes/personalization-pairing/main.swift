import Foundation
import CryptoKit

// Probe for the PersonalizationPairingCore section of
// Hermes/FeedHostProjection.swift (extracted verbatim with the wire and
// enrollment record cores). Synthetic keys and an in-memory vault only: no
// Keychain, network, host install, simulator or device.
//
//   probe unit
//   probe device <server-address> <server-install-id> <profile>
//       line protocol on stdin/stdout, driven by exchange.py

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: In-memory vault with failure injection

final class MemoryVault: PersonalizationPairingVault {
    var items: [String: String] = [:]
    var writes = 0
    var failReadAfterRecordWrite = false
    var writesAfter = 0
    var failWrite: Int? = nil          // 1-based write number that fails
    var failAllWrites = false
    var failDeletes = false
    var lockedReads = false
    var corruptOnWrite: String? = nil  // key whose stored value is altered

    func read(_ key: String) throws -> String? {
        if lockedReads { throw CocoaError(.fileReadUnknown) }
        if failReadAfterRecordWrite, writesAfter >= 2 {
            writesAfter += 1
            return (items[key] ?? "") + "x"
        }
        writesAfter += 1
        return items[key]
    }
    func write(_ value: String, for key: String) -> Bool {
        writes += 1
        if failAllWrites || failWrite == writes { return false }
        if key == corruptOnWrite, items[key] == nil { items[key] = value + "x" }
        else { items[key] = value }
        return true
    }
    func delete(_ key: String) -> Bool {
        if failDeletes { return false }
        items.removeValue(forKey: key)
        return true
    }
}

func signer(from vault: MemoryVault, record: PersonalizationEnrollmentRecord) -> ((Data) throws -> Data)? {
    // Mirrors PersonalizationKeychainEnrollments.signer(for:).
    guard let text = vault.items[PersonalizationPairingStore.deviceKeyName(record.enrollmentID)],
          let raw = PersonalizationWire.decodeBase64url(text, size: 32),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw),
          PersonalizationWire.base64url(key.publicKey.rawRepresentation) == record.devicePublicKey else { return nil }
    return { try key.signature(for: $0) }
}

func describe(_ error: Error) -> String {
    if let e = error as? PersonalizationPairingError {
        switch e {
        case .malformed: return "malformed"
        case .signature: return "signature"
        case .scopeMismatch: return "scopeMismatch"
        case .expired: return "expired"
        case .ended: return "ended"
        case .storage(let rolledBack): return "storage(rolledBack:\(rolledBack))"
        }
    }
    return String(describing: error)
}

// MARK: Device mode (Swift side of the real host ceremony)

func deviceMode(_ args: [String]) -> Int32 {
    let positional = args
    let context = PersonalizationPairingContext(serverInstallID: positional[3], serverAddress: positional[2],
                                               profile: positional[4])
    let scope = CocoSettingsScope(server: StoredHermesServer(address: positional[2], installID: positional[3]), profile: positional[4])
    let vault = MemoryVault()
    func emit(_ tag: String, _ value: String) { print(tag + " " + value); fflush(stdout) }
    guard let invitation = readLine(strippingNewline: true) else { emit("ERROR", "eof"); return 1 }
    let session: PersonalizationPairingSession
    do {
        session = try PersonalizationPairingSession(scannedInvitation: Data(invitation.utf8), context: context,
            knownDeviceKeys: [], now: Date(), uptime: PersonalizationLease.continuousNow())
    } catch {
        emit("ERROR", describe(error)); emit("VAULT", String(vault.items.count)); return 0
    }
    emit("RESPONSE", String(decoding: session.response, as: UTF8.self))
    emit("CODE", PersonalizationPairing.displayCode(session.code))
    guard let line = readLine(strippingNewline: true) else { emit("ERROR", "eof"); return 1 }
    if line == "CANCEL" {
        session.cancel()
        let late = (try? session.acceptReceipt(Data("{}".utf8), now: Date(), uptime: PersonalizationLease.continuousNow())) == nil
        emit("CANCELLED", "state=\(session.state) late_receipt_refused=\(late) vault=\(vault.items.count)")
        return 0
    }
    guard line.hasPrefix("RECEIPT ") else { emit("ERROR", "protocol"); return 1 }
    let completion: PersonalizationPairingCompletion
    do {
        completion = try session.acceptReceipt(Data(line.dropFirst(8).utf8), now: Date(),
                                               uptime: PersonalizationLease.continuousNow())
    } catch {
        emit("ERROR", describe(error)); emit("VAULT", String(vault.items.count)); return 0
    }
    guard let verified = completion.record.verified(for: scope, now: Date()) else {
        emit("ERROR", "record-not-verified"); return 1
    }
    do { _ = try PersonalizationPairingStore.commit(completion, vault: vault) }
    catch { emit("ERROR", describe(error)); return 1 }
    guard let sign = signer(from: vault, record: completion.record) else { emit("ERROR", "no-signer"); return 1 }
    let recordJSON = try! JSONEncoder().encode(completion.record)
    emit("RECORD", String(decoding: recordJSON, as: UTF8.self))
    emit("VAULT", String(vault.items.count))
    // First signed bootstrap with the stored key, as the coordinator sends it.
    let body = Data("{}".utf8)
    let request = try! PersonalizationSignature.sign(route: "/v1/bootstrap", body: body, audience: verified.audience,
        issuedAt: Date(), nonce: Data((0..<32).map { _ in UInt8.random(in: 0...255) }), signer: sign)
    let headers = try! PersonalizationSignature.outboundHeaders(request.headers)
    let out = try! JSONSerialization.data(withJSONObject: ["headers": headers.map { [$0.0, $0.1] },
                                                           "nonce": request.nonce])
    emit("REQUEST", String(decoding: out, as: UTF8.self))
    guard let reply = readLine(strippingNewline: true), reply.hasPrefix("REPLY "),
          let object = try? JSONSerialization.jsonObject(with: Data(reply.dropFirst(6).utf8)) as? [String: String],
          let replyBody = Data(base64Encoded: object["body"] ?? "") else { emit("ERROR", "reply"); return 1 }
    do {
        let epoch = try PersonalizationSignature.verifyResponse(route: "/v1/bootstrap", audience: verified.audience,
            nonce: request.nonce, status: 200, cacheControl: object["cache_control"], epochHeader: object["epoch"],
            signatureHeader: object["signature"], body: replyBody)
        var tampered = replyBody; tampered.append(0x20)
        let tamperedRejected = (try? PersonalizationSignature.verifyResponse(route: "/v1/bootstrap",
            audience: verified.audience, nonce: request.nonce, status: 200, cacheControl: object["cache_control"],
            epochHeader: object["epoch"], signatureHeader: object["signature"], body: tampered)) == nil
        emit("VERIFIED", "epoch=\(epoch.map(String.init) ?? "nil") tampered_rejected=\(tamperedRejected)")
    } catch {
        emit("ERROR", "response-" + String(describing: error)); return 1
    }
    return 0
}

// MARK: Unit mode

var passes = 0
var failures = 0
func check(_ name: String, _ ok: Bool) {
    if ok { passes += 1 } else { failures += 1; print("FAIL:", name) }
}
func error(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch { return describe(error) }
}

let installation = Curve25519.Signing.PrivateKey()
let now = Date()
let server = "https://host.example.test:8443"
let context = PersonalizationPairingContext(serverInstallID: "srv-install", serverAddress: server, profile: "default")
let scope = CocoSettingsScope(server: StoredHermesServer(address: server, installID: "srv-install"), profile: "default")

struct Fixture {
    var pairingID = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    var challenge = PersonalizationWire.base64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
    var installationID = "fixture-install", principalID = "fixture-principal"
    var profileID = "fixture-profile", scopeID = "fixture-scope"
    var epoch: Int64 = 1
    var installationPublicKey = PersonalizationWire.base64url(installation.publicKey.rawRepresentation)
    var hermesProfile = "default"
    var endpoint = "https://host.example.test:8443/api/plugins/coco-personalization"
    var routes = ["/v1/bootstrap", "/v1/sync"]
    var issuedAt = PersonalizationWire.stamp(now.addingTimeInterval(-1))
    var expiresAt = PersonalizationWire.stamp(now.addingTimeInterval(299))
    var enrollmentExpiresAt = PersonalizationWire.stamp(now.addingTimeInterval(30 * 86_400))
    var signature = ""

    func transcript() -> Data {
        PersonalizationPairing.invitationTranscript(pairingID: pairingID, challenge: challenge,
            installationID: installationID, principalID: principalID, profileID: profileID, scopeID: scopeID,
            authorizationEpoch: epoch, installationPublicKey: installationPublicKey, hermesProfile: hermesProfile,
            endpoint: endpoint, routes: routes, issuedAt: issuedAt, expiresAt: expiresAt,
            enrollmentExpiresAt: enrollmentExpiresAt)
    }

    func signed(_ key: Curve25519.Signing.PrivateKey = installation) -> Fixture {
        var copy = self
        copy.signature = PersonalizationWire.base64url(try! key.signature(for: transcript()))
        return copy
    }

    func signed(endpoint: String) -> Fixture {
        var copy = self
        copy.endpoint = endpoint
        return copy.signed()
    }

    func dict() -> [String: Any] {
        ["kind": "coco_pairing_invitation", "version": 1, "pairing_id": pairingID, "challenge": challenge,
         "installation_id": installationID, "principal_id": principalID, "profile_id": profileID, "scope_id": scopeID,
         "authorization_epoch": epoch, "installation_public_key": installationPublicKey,
         "hermes_profile": hermesProfile, "endpoint": endpoint, "routes": routes, "issued_at": issuedAt,
         "expires_at": expiresAt, "enrollment_expires_at": enrollmentExpiresAt, "signature": signature]
    }

    func data(_ edit: (inout [String: Any]) -> Void = { _ in }) -> Data {
        var d = dict()
        edit(&d)
        return try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

func invitationError(_ data: Data, context c: PersonalizationPairingContext = context, known: [Data] = [],
                     at date: Date = now) -> String? {
    error { _ = try PersonalizationPairing.verifyInvitation(data, context: c, knownDeviceKeys: known, now: date) }
}

func receipt(_ session: PersonalizationPairingSession, enrollmentID: String = "enr-1",
             key: Curve25519.Signing.PrivateKey = installation, pairingID: String? = nil,
             signedID: String? = nil, extra: [String: Any] = [:]) -> Data {
    let signature = try! key.signature(for: PersonalizationPairing.receiptTranscript(digest: session.invitation.digest,
        devicePublicKey: session.devicePublicKey, enrollmentID: signedID ?? enrollmentID))
    var d: [String: Any] = ["kind": "coco_pairing_receipt", "version": 1,
                            "pairing_id": pairingID ?? session.invitation.pairingID,
                            "enrollment_id": enrollmentID, "signature": PersonalizationWire.base64url(signature)]
    for (k, v) in extra { d[k] = v }
    return try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
}

func newSession(_ fixture: Fixture = Fixture().signed(), uptime: TimeInterval = 1000,
                known: [Data] = []) -> PersonalizationPairingSession {
    try! PersonalizationPairingSession(scannedInvitation: fixture.data(), context: context, knownDeviceKeys: known,
                                       now: now, uptime: uptime)
}

func unitMode() -> Int32 {
    // 1. Happy invitation, response and code.
    let base = Fixture().signed()
    check("valid invitation verifies", invitationError(base.data()) == nil)
    let invitation = try! PersonalizationPairing.verifyInvitation(base.data(), context: context, knownDeviceKeys: [], now: now)
    check("digest is sha256 of transcript", invitation.digest == PersonalizationWire.sha256Hex(base.transcript()))
    let session = newSession(base)
    let response = try! JSONSerialization.jsonObject(with: session.response) as! [String: Any]
    check("response key set", Set(response.keys) == ["kind", "version", "pairing_id", "device_public_key", "signature"])
    check("response kind/version/id", response["kind"] as? String == "coco_pairing_response"
          && response["version"] as? Int == 1 && response["pairing_id"] as? String == base.pairingID)
    let device = PersonalizationWire.decodeBase64url(response["device_public_key"] as! String, size: 32)!
    let proof = PersonalizationWire.decodeBase64url(response["signature"] as! String, size: 64)!
    check("proof verifies over digest", try! Curve25519.Signing.PublicKey(rawRepresentation: device)
          .isValidSignature(proof, for: Data("COCO-PAIRING-PROOF-V1\n\(invitation.digest)\n\(session.devicePublicKey)\n".utf8)))
    check("response under 4096 bytes", session.response.count < 4096)
    check("code is 12 Crockford chars", session.code.count == 12
          && session.code.allSatisfy { PersonalizationPairing.crockford.contains($0) })
    let display = PersonalizationPairing.displayCode(session.code)
    check("display XXXX-XXXX-XXXX", display.count == 14 && Array(display)[4] == "-" && Array(display)[9] == "-")
    let sas = Array(SHA256.hash(data: Data("COCO-PAIRING-SAS-V1\n\(invitation.digest)\n\(session.devicePublicKey)\n".utf8)))
    var v: UInt64 = 0; for b in sas[0..<8] { v = v << 8 | UInt64(b) }; v >>= 4
    let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    check("code independent recompute", session.code == String((0..<12).map { alphabet[Int((v >> UInt64(55 - 5 * $0)) & 31)] }))
    check("two sessions use different keys", newSession(base).devicePublicKey != session.devicePublicKey)

    // 2. Signature and shape failures.
    var tampered = base; tampered.scopeID = "other-scope"
    check("tampered field", invitationError(tampered.data()) == "signature")
    check("tampered epoch", invitationError(base.data { $0["authorization_epoch"] = 2 }) == "signature")
    check("tampered routes", invitationError(base.data { $0["routes"] = ["/v1/bootstrap", "/v1/settings", "/v1/sync"] }) == "signature")
    check("other signer", invitationError(Fixture().signed(Curve25519.Signing.PrivateKey()).data()) == "signature")
    var swapped = Fixture(); swapped.installationPublicKey = PersonalizationWire.base64url(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
    check("substituted embedded key", invitationError(swapped.signed().data()) == "signature")
    check("extra key", invitationError(base.data { $0["extra"] = "x" }) == "malformed")
    check("missing key", invitationError(base.data { $0.removeValue(forKey: "challenge") }) == "malformed")
    check("wrong kind", invitationError(base.data { $0["kind"] = "coco_pairing_receipt" }) == "malformed")
    check("version 2", invitationError(base.data { $0["version"] = 2 }) == "malformed")
    check("version string", invitationError(base.data { $0["version"] = "1" }) == "malformed")
    var floatText = String(decoding: base.data(), as: UTF8.self)
    floatText = floatText.replacingOccurrences(of: "\"version\":1", with: "\"version\":1.0")
    check("version float", invitationError(Data(floatText.utf8)) == "malformed")
    let dupText = String(decoding: base.data(), as: UTF8.self).replacingOccurrences(of: "{\"authorization_epoch\"",
        with: "{\"scope_id\":\"x\",\"authorization_epoch\"")
    check("duplicate key", invitationError(Data(dupText.utf8)) == "malformed")
    check("epoch float", invitationError(Data(String(decoding: base.data(), as: UTF8.self)
        .replacingOccurrences(of: "\"authorization_epoch\":1", with: "\"authorization_epoch\":1.0").utf8)) == "malformed")
    var epochZero = Fixture(); epochZero.epoch = 0
    check("epoch 0", invitationError(epochZero.signed().data()) == "malformed")
    check("oversized", invitationError(base.data { $0["challenge"] = String(repeating: "A", count: 4100) }) == "malformed")
    check("trailing data", invitationError(base.data() + Data(" x".utf8)) == "malformed")
    check("padded signature", invitationError(base.data { $0["signature"] = base.signature + "==" }) == "malformed")
    var upper = Fixture(); upper.pairingID = upper.pairingID.uppercased() + ""
    if upper.pairingID.contains(where: { $0.isLetter }) {
        check("uppercase pairing id", invitationError(upper.signed().data()) == "malformed")
    }
    var shortID = Fixture(); shortID.pairingID = "abc"
    check("short pairing id", invitationError(shortID.signed().data()) == "malformed")
    var badID = Fixture(); badID.scopeID = "-bad"
    check("invalid scope id", invitationError(badID.signed().data()) == "malformed")
    var badChallenge = Fixture(); badChallenge.challenge = PersonalizationWire.base64url(Data(count: 31))
    check("31-byte challenge", invitationError(badChallenge.signed().data()) == "malformed")
    var badStamp = Fixture(); badStamp.expiresAt = "2026-12-18T12:00:00Z"
    check("stamp without millis", invitationError(badStamp.signed().data()) == "malformed")
    check("empty", invitationError(Data()) == "malformed")

    // 3. Scope checks (all properly signed).
    var otherProfile = Fixture(); otherProfile.hermesProfile = "work"
    check("profile mismatch", invitationError(otherProfile.signed().data()) == "scopeMismatch")
    for (name, endpoint) in [("http endpoint", "http://host.example.test:8443/api/plugins/coco-personalization"),
                             ("other host", "https://evil.example.test:8443/api/plugins/coco-personalization"),
                             ("other port", "https://host.example.test:9443/api/plugins/coco-personalization"),
                             ("default port", "https://host.example.test/api/plugins/coco-personalization"),
                             ("query", "https://host.example.test:8443/api/plugins/coco-personalization?x=1"),
                             ("trailing slash", "https://host.example.test:8443/api/plugins/coco-personalization/"),
                             ("dot segment", "https://host.example.test:8443/api/../coco-personalization"),
                             ("userinfo", "https://u:***@host.example.test:8443/api/plugins/coco-personalization")] {
        var fixture = Fixture(); fixture.endpoint = endpoint
        check(name, invitationError(fixture.signed().data()) == "scopeMismatch")
    }
    var upperHost = Fixture(); upperHost.endpoint = "https://HOST.example.test:8443/api/plugins/coco-personalization"
    check("host compare is case-insensitive", invitationError(upperHost.signed().data()) == nil)
    check("saved address without scheme", invitationError(base.data(), context: PersonalizationPairingContext(
        serverInstallID: "srv-install", serverAddress: "host.example.test:8443", profile: "default")) == nil)
    check("saved address with default port omits it", invitationError(
        Fixture().signed(endpoint: "https://host.example.test/api/plugins/coco-personalization").data(),
        context: PersonalizationPairingContext(serverInstallID: "srv-install",
                                              serverAddress: "https://host.example.test:443",
                                              profile: "default")) == nil)
    check("http server", invitationError(base.data(), context: PersonalizationPairingContext(serverInstallID: "srv-install",
        serverAddress: "http://host.example.test:8443", profile: "default")) == "scopeMismatch")
    check("empty install id", invitationError(base.data(), context: PersonalizationPairingContext(serverInstallID: "",
        serverAddress: server, profile: "default")) == "scopeMismatch")
    for (name, routes) in [("unsorted", ["/v1/sync", "/v1/bootstrap"]), ("missing sync", ["/v1/bootstrap"]),
                           ("missing bootstrap", ["/v1/feedback", "/v1/sync"]),
                           ("execution route", ["/v1/bootstrap", "/v1/execute", "/v1/sync"]),
                           ("duplicate route", ["/v1/bootstrap", "/v1/sync", "/v1/sync"])] {
        var f = Fixture(); f.routes = routes
        check(name, invitationError(f.signed().data()) == "scopeMismatch")
    }
    var more = Fixture(); more.routes = ["/v1/bootstrap", "/v1/feedback", "/v1/sync"]
    check("extra data route accepted", invitationError(more.signed().data()) == nil)
    check("installation key equals a device key",
          invitationError(base.data(), known: [installation.publicKey.rawRepresentation]) == "scopeMismatch")

    // 4. Time.
    check("expired invitation", invitationError(base.data(), at: now.addingTimeInterval(300)) == "expired")
    var longTTL = Fixture(); longTTL.expiresAt = PersonalizationWire.stamp(now.addingTimeInterval(400))
    check("ttl over 5 minutes", invitationError(longTTL.signed().data()) == "expired")
    var backwards = Fixture(); backwards.issuedAt = PersonalizationWire.stamp(now.addingTimeInterval(299))
    check("issued not before expiry", invitationError(backwards.signed().data()) == "expired")
    var longEnrollment = Fixture(); longEnrollment.enrollmentExpiresAt = PersonalizationWire.stamp(now.addingTimeInterval(91 * 86_400))
    check("enrollment over 90 days", invitationError(longEnrollment.signed().data()) == "expired")
    var pastEnrollment = Fixture(); pastEnrollment.enrollmentExpiresAt = PersonalizationWire.stamp(now.addingTimeInterval(-1))
    check("enrollment in the past", invitationError(pastEnrollment.signed().data()) == "expired")

    // 5. Session key rules.
    check("host key as device key refused", error {
        _ = try PersonalizationPairingSession(scannedInvitation: base.data(), context: context, knownDeviceKeys: [],
                                              now: now, uptime: 1000, makeKey: { installation })
    } == "scopeMismatch")
    let reused = Curve25519.Signing.PrivateKey()
    check("earlier device key refused", error {
        _ = try PersonalizationPairingSession(scannedInvitation: base.data(), context: context,
            knownDeviceKeys: [reused.publicKey.rawRepresentation], now: now, uptime: 1000, makeKey: { reused })
    } == "scopeMismatch")

    // 6. Receipts.
    let ok = newSession(base)
    let completion = try? ok.acceptReceipt(receipt(ok), now: now, uptime: 1001)
    check("valid receipt", completion != nil && ok.state == .completed)
    if let completion {
        let r = completion.record
        check("record fields", r.version == 1 && r.serverInstallID == "srv-install" && r.serverAddress == server
              && r.hermesProfile == "default" && r.endpoint == base.endpoint && r.enrollmentID == "enr-1"
              && r.installationID == base.installationID && r.principalID == base.principalID
              && r.profileID == base.profileID && r.scopeID == base.scopeID
              && r.installationPublicKey == base.installationPublicKey && r.devicePublicKey == ok.devicePublicKey
              && r.routes == base.routes && r.expiresAt == base.enrollmentExpiresAt)
        check("record passes verified(for:now:)", r.verified(for: scope, now: now) != nil)
        check("record rejected for other profile", r.verified(for: CocoSettingsScope(server: scope.server, profile: "work"), now: now) == nil)
        let raw = PersonalizationWire.decodeBase64url(completion.privateKey, size: 32)!
        check("private key matches", PersonalizationWire.base64url(try! Curve25519.Signing.PrivateKey(rawRepresentation: raw)
              .publicKey.rawRepresentation) == r.devicePublicKey)
    }
    check("receipt reuse refused", error { _ = try ok.acceptReceipt(receipt(ok), now: now, uptime: 1001) } == "ended")
    func receiptCase(_ name: String, _ expected: String, _ make: (PersonalizationPairingSession) -> Data,
                     now date: Date = now, uptime: TimeInterval = 1001) {
        let s = newSession(base)
        check(name, error { _ = try s.acceptReceipt(make(s), now: date, uptime: uptime) } == expected)
        check(name + " ends session", s.state == .ended
              && error { _ = try s.acceptReceipt(receipt(s), now: now, uptime: 1001) } == "ended")
    }
    receiptCase("receipt wrong pairing id", "scopeMismatch") { receipt($0, pairingID: String(repeating: "0", count: 32)) }
    receiptCase("receipt substituted enrollment id", "signature") { receipt($0, enrollmentID: "enr-2", signedID: "enr-1") }
    receiptCase("receipt other signer", "signature") { receipt($0, key: Curve25519.Signing.PrivateKey()) }
    receiptCase("receipt extra key", "malformed") { receipt($0, extra: ["x": 1]) }
    receiptCase("receipt invalid enrollment id", "malformed") { receipt($0, enrollmentID: "-x") }
    receiptCase("receipt wrong kind", "malformed") { receipt($0, extra: ["kind": "coco_pairing_response"]) }
    receiptCase("receipt after monotonic deadline", "expired", { receipt($0) }, uptime: 1300)
    receiptCase("receipt after wall expiry", "expired", { receipt($0) }, now: now.addingTimeInterval(300))
    let cancelled = newSession(base)
    cancelled.cancel()
    check("receipt after cancel", error { _ = try cancelled.acceptReceipt(receipt(cancelled), now: now, uptime: 1001) } == "ended")
    // Deadline is capped by the invitation's remaining lifetime.
    var shortLife = Fixture(); shortLife.expiresAt = PersonalizationWire.stamp(now.addingTimeInterval(30))
    let short = newSession(shortLife.signed())
    check("deadline capped by expiry", abs(short.deadline - 1030) < 0.01 && !short.isLive(now: now, uptime: 1031))

    // 7. Keychain commit and rollback (in-memory vault).
    func completed(_ id: String = "enr-1") -> PersonalizationPairingCompletion {
        let s = newSession(base)
        return try! s.acceptReceipt(receipt(s, enrollmentID: id), now: now, uptime: 1001)
    }
    let recordKey = PersonalizationPairingStore.recordKey(serverInstallID: "srv-install", serverAddress: server, profile: "default")!
    let expectedKey = "coco.personalization.enrollment." + PersonalizationWire.sha256Hex(Data("srv-install\n\(server)\ndefault".utf8)).prefix(32)
    check("record key formula unchanged", recordKey == expectedKey)
    check("device key name", PersonalizationPairingStore.deviceKeyName("enr-1") == "coco.personalization.device-key.enr-1")

    let first = completed("enr-1")
    let vault = MemoryVault()
    let outcome = try? PersonalizationPairingStore.commit(first, vault: vault)
    check("fresh commit", outcome == PersonalizationPairingStore.Outcome(recordKey: recordKey, replacedEnrollmentID: nil,
                                                                         retiredPreviousKey: true))
    check("fresh commit writes key then record", vault.items.count == 2
          && vault.items["coco.personalization.device-key.enr-1"] == first.privateKey)
    let stored = vault.items[recordKey].flatMap { try? JSONDecoder().decode(PersonalizationEnrollmentRecord.self, from: Data($0.utf8)) }
    check("stored record decodes and verifies", stored == first.record && stored?.verified(for: scope, now: now) != nil)
    check("stored key signs as enrolled", signer(from: vault, record: first.record) != nil)

    let second = completed("enr-2")
    let snapshot = vault.items
    let failKey = MemoryVault(); failKey.items = snapshot; failKey.failWrite = 1
    check("device key write failure", error { _ = try PersonalizationPairingStore.commit(second, vault: failKey) } == "storage(rolledBack:true)"
          && failKey.items == snapshot)
    let failRecord = MemoryVault(); failRecord.items = snapshot; failRecord.failWrite = 2
    check("record write failure rolls back", error { _ = try PersonalizationPairingStore.commit(second, vault: failRecord) } == "storage(rolledBack:true)"
          && failRecord.items == snapshot)
    let staleRead = MemoryVault(); staleRead.items = snapshot; staleRead.failReadAfterRecordWrite = true
    check("read-back mismatch rolls back", error { _ = try PersonalizationPairingStore.commit(second, vault: staleRead) } == "storage(rolledBack:true)"
          && staleRead.items == snapshot)
    let brokenRestore = MemoryVault(); brokenRestore.items = snapshot; brokenRestore.failReadAfterRecordWrite = true
    brokenRestore.failDeletes = true
    check("failed restore reports false", error { _ = try PersonalizationPairingStore.commit(second, vault: brokenRestore) } == "storage(rolledBack:false)")
    let corruptKey = MemoryVault(); corruptKey.items = snapshot; corruptKey.failReadAfterRecordWrite = true
    check("key read-back mismatch rolls back", error { _ = try PersonalizationPairingStore.commit(second, vault: corruptKey) } == "storage(rolledBack:true)"
          && corruptKey.items == snapshot)
    let locked = MemoryVault(); locked.items = snapshot; locked.lockedReads = true
    check("locked keychain writes nothing", error { _ = try PersonalizationPairingStore.commit(second, vault: locked) } == "storage(rolledBack:true)"
          && locked.writes == 0 && locked.items == snapshot)
    let brokenRollback = MemoryVault(); brokenRollback.items = snapshot; brokenRollback.failWrite = 2; brokenRollback.failDeletes = true
    check("failed rollback is reported", error { _ = try PersonalizationPairingStore.commit(second, vault: brokenRollback) } == "storage(rolledBack:false)")
    let sameID = MemoryVault(); sameID.items = snapshot
    sameID.items.removeValue(forKey: "coco.personalization.device-key.enr-1")
    let sameSnapshot = sameID.items
    check("reused enrollment id refused", error { _ = try PersonalizationPairingStore.commit(completed("enr-1"), vault: sameID) } == "storage(rolledBack:true)"
          && sameID.items == sameSnapshot)
    let existingKey = MemoryVault(); existingKey.items = snapshot; existingKey.items["coco.personalization.device-key.enr-2"] = "old"
    let existingSnapshot = existingKey.items
    check("existing device key never overwritten", error { _ = try PersonalizationPairingStore.commit(second, vault: existingKey) } == "storage(rolledBack:true)"
          && existingKey.items == existingSnapshot)
    let mismatched = PersonalizationPairingCompletion(record: second.record, privateKey: first.privateKey)
    check("key/record mismatch refused", error { _ = try PersonalizationPairingStore.commit(mismatched, vault: MemoryVault()) } == "storage(rolledBack:true)")
    let replace = try? PersonalizationPairingStore.commit(second, vault: vault)
    check("replacement commit", replace == PersonalizationPairingStore.Outcome(recordKey: recordKey, replacedEnrollmentID: "enr-1",
                                                                              retiredPreviousKey: true))
    check("replacement retires old key", vault.items.count == 2 && vault.items["coco.personalization.device-key.enr-1"] == nil
          && vault.items["coco.personalization.device-key.enr-2"] == second.privateKey)

    print("pairing unit: \(passes) passed, \(failures) failed")
    return failures == 0 ? 0 : 1
}

let arguments = CommandLine.arguments
if arguments.count == 5 && arguments[1] == "device" {
    exit(deviceMode(arguments))
} else if arguments.count == 2 && arguments[1] == "unit" {
    exit(unitMode())
} else {
    print("usage: probe unit | probe device <server> <install-id> <profile>")
    exit(2)
}
