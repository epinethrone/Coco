import Testing
import Foundation
import CryptoKit
@testable import Hermes

private final class InMemoryPairingVault: PersonalizationPairingVault {
    var items: [String: String] = [:]
    func read(_ key: String) throws -> String? { items[key] }
    func write(_ value: String, for key: String) -> Bool { items[key] = value; return true }
    func delete(_ key: String) -> Bool { items.removeValue(forKey: key) != nil }
}

private struct DeviceEnrollmentFixture {
    let installation = Curve25519.Signing.PrivateKey()
    let device = Curve25519.Signing.PrivateKey()
    let pairingID = String(repeating: "1", count: 32)
    let enrollmentID = "enrollment-0001"
    let now = Date(timeIntervalSince1970: 1_798_588_800)
    let expiresAt = "2027-01-30T00:00:00.000Z"
    let context = PersonalizationPairingContext(serverInstallID: "installation-0001",
                                              serverAddress: "example.test", profile: "default")

    func encoded(_ data: Data) -> String { PersonalizationWire.base64url(data) }

    func invite(kind: String = "coco_dashboard_pairing_invitation",
                domain: String = "COCO-DASHBOARD-PAIRING-INVITATION-V1",
                installationID: String = "installation-0001", host: String = "example.test",
                profile: String = "default", pairingID: String? = nil) throws -> Data {
        let pairing = pairingID ?? self.pairingID
        let challenge = encoded(Data(repeating: 7, count: 32))
        let key = encoded(installation.publicKey.rawRepresentation)
        let endpoint = "https://\(host)/api/plugins/coco-personalization"
        let issued = "2026-12-29T23:59:30.000Z"
        let expires = "2026-12-30T00:04:30.000Z"
        let routes = ["/v1/bootstrap", "/v1/sync"]
        let lines = [domain, pairing, challenge, installationID, "principal-0001", profile,
                     "scope-0001", "3", key, profile, endpoint, routes.joined(separator: ","),
                     issued, expires, expiresAt, ""]
        let signature = try installation.signature(for: Data(lines.joined(separator: "\n").utf8))
        return try JSONSerialization.data(withJSONObject: [
            "kind": kind, "version": 1, "pairing_id": pairing, "challenge": challenge,
            "installation_id": installationID, "principal_id": "principal-0001", "profile_id": profile,
            "scope_id": "scope-0001", "authorization_epoch": 3, "installation_public_key": key,
            "hermes_profile": profile, "endpoint": endpoint, "routes": routes,
            "issued_at": issued, "expires_at": expires, "enrollment_expires_at": expiresAt,
            "signature": encoded(signature),
        ])
    }

    func session(_ invitation: Data? = nil) throws -> PersonalizationPairingSession {
        try PersonalizationPairingSession(scannedInvitation: invitation ?? invite(), context: context,
            knownDeviceKeys: [], now: now, uptime: 100, mode: .dashboard, makeKey: { device })
    }

    func receipt(for session: PersonalizationPairingSession, signingKey: Curve25519.Signing.PrivateKey? = nil,
                 digest: String? = nil, extras: [String: Any] = [:]) throws -> Data {
        let lines = ["COCO-PAIRING-RECEIPT-V1", digest ?? session.invitation.digest,
                     session.devicePublicKey, enrollmentID, ""]
        let signature = try (signingKey ?? installation).signature(for: Data(lines.joined(separator: "\n").utf8))
        var object: [String: Any] = ["kind": "coco_pairing_receipt", "version": 1, "pairing_id": pairingID,
                                     "enrollment_id": enrollmentID, "signature": encoded(signature)]
        object.merge(extras) { _, rhs in rhs }
        return try JSONSerialization.data(withJSONObject: object)
    }
}

@Suite("In-app single-scan device enrollment")
struct DeviceEnrollmentTests {
    @Test func validScannedInvitationReceiptVerifiesAndCommits() throws {
        let f = DeviceEnrollmentFixture()
        let session = try f.session()
        let proof = try #require(JSONSerialization.jsonObject(with: session.response) as? [String: Any])
        let signature = try #require(proof["signature"] as? String)
        let sig = try #require(PersonalizationWire.decodeBase64url(signature, size: 64))
        let lines = ["COCO-PAIRING-PROOF-V1", session.invitation.digest, session.devicePublicKey, ""]
        #expect(f.device.publicKey.isValidSignature(sig, for: Data(lines.joined(separator: "\n").utf8)))
        #expect(proof["pairing_id"] as? String == f.pairingID)

        let receipt = try f.receipt(for: session)
        let completion = try session.acceptReceipt(receipt, now: f.now, uptime: 101)
        let vault = InMemoryPairingVault()
        let outcome = try PersonalizationPairingStore.commit(completion, vault: vault)
        let recordText = try #require(try vault.read(outcome.recordKey))
        let stored = try JSONDecoder().decode(PersonalizationEnrollmentRecord.self, from: Data(recordText.utf8))
        #expect(stored.enrollmentID == f.enrollmentID)
        #expect(stored.devicePublicKey == session.devicePublicKey)
        #expect(stored.installationPublicKey == f.encoded(f.installation.publicKey.rawRepresentation))
        #expect(stored.expiresAt == f.expiresAt)
        #expect(stored.routes == ["/v1/bootstrap", "/v1/sync"])
        #expect(try vault.read(PersonalizationPairingStore.deviceKeyName(f.enrollmentID)) == completion.privateKey)
        #expect(throws: PersonalizationPairingError.ended) {
            try session.acceptReceipt(receipt, now: f.now, uptime: 101)
        }
    }

    @Test func rejectsDifferentReceiptSignerEvenWithSameInvitationDigest() throws {
        let f = DeviceEnrollmentFixture()
        let session = try f.session()
        let receipt = try f.receipt(for: session, signingKey: Curve25519.Signing.PrivateKey())
        #expect(throws: PersonalizationPairingError.signature) {
            try session.acceptReceipt(receipt, now: f.now, uptime: 101)
        }
        #expect(session.state == .ended)
    }

    @Test func rejectsReceiptForAnotherDigestOrMetadata() throws {
        let f = DeviceEnrollmentFixture()
        let s = try f.session()
        let other = try f.session(f.invite(pairingID: String(repeating: "2", count: 32)))
        let receipt = try f.receipt(for: s, digest: other.invitation.digest)
        #expect(throws: PersonalizationPairingError.signature) {
            try s.acceptReceipt(receipt, now: f.now, uptime: 101)
        }
        let s2 = try f.session()
        let extra = try f.receipt(for: s2, extras: ["digest": s2.invitation.digest])
        #expect(throws: PersonalizationPairingError.malformed) {
            try s2.acceptReceipt(extra, now: f.now, uptime: 101)
        }
    }

    @Test func expiresOnWallOrContinuousClock() throws {
        let f = DeviceEnrollmentFixture()
        let s = try f.session()
        let receipt = try f.receipt(for: s)
        #expect(throws: PersonalizationPairingError.expired) {
            try s.acceptReceipt(receipt, now: f.now, uptime: s.deadline)
        }
        let s2 = try f.session()
        #expect(throws: PersonalizationPairingError.expired) {
            try s2.acceptReceipt(receipt, now: s2.invitation.expires, uptime: 101)
        }
    }

    @Test func rejectsOfflineSignatureWithDashboardLabel() throws {
        let f = DeviceEnrollmentFixture()
        let offline = try f.invite(domain: "COCO-PAIRING-INVITATION-V1")
        #expect(throws: PersonalizationPairingError.signature) { try f.session(offline) }
    }

    @Test func refusesAnotherInstallationOriginOrProfileBeforeMakingKey() throws {
        let f = DeviceEnrollmentFixture()
        for invite in try [f.invite(installationID: "other"), f.invite(host: "other.test"), f.invite(profile: "other")] {
            var generated = false
            #expect(throws: PersonalizationPairingError.scopeMismatch) {
                try PersonalizationPairingSession(scannedInvitation: invite, context: f.context,
                    knownDeviceKeys: [], now: f.now, uptime: 100, mode: .dashboard,
                    makeKey: { generated = true; return f.device })
            }
            #expect(!generated)
        }
    }
}
