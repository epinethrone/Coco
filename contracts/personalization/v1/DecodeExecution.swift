import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// Synthetic cross-language contract probe only; not production admission/decoder.
enum Invalid: Error { case contract }
func require(_ value: Bool) throws { if !value { throw Invalid.contract } }
func digest(_ text: String) throws -> String {
    let bytes = Data(text.utf8)
    #if canImport(CryptoKit)
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    #else
    let proc = Process(), input = Pipe(), output = Pipe()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    proc.arguments = ["dgst", "-sha256", "-binary"]
    proc.standardInput = input
    proc.standardOutput = output
    try proc.run()
    input.fileHandleForWriting.write(bytes)
    try input.fileHandleForWriting.close()
    let hash = output.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    try require(proc.terminationStatus == 0 && hash.count == 32)
    return hash.map { String(format: "%02x", $0) }.joined()
    #endif
}
func sameBytes(_ left: String?, _ right: String?) -> Bool {
    guard let left, let right else { return left == nil && right == nil }
    return Data(left.utf8) == Data(right.utf8)
}
struct Scope: Codable, Equatable {
    let installation_id, principal_id, profile_id, scope_id: String
    let authorization_epoch: Int64
}
struct Target: Codable, Equatable {
    let session_id, session_incarnation, kind, operation_id: String
}
struct Source: Codable, Equatable {
    let source_id, record_id, revision, grant_id, grant_revision: String
}
struct Requirement: Codable, Equatable {
    let capability_id, revision, operation_id: String
    let connection_id, connection_revision, capability_grant_id, capability_grant_revision: String?
}
struct Intent: Codable, Equatable {
    let mode: String
    let text, sha256, template_id, template_revision: String?
}
struct Offer: Codable, Equatable {
    let mode: String
    let template_id, template_revision: String?
}
struct Proposal: Codable {
    let id, revision, readiness: String
    let execution_offer: Offer
    let sources: [Source]
    let requirements: [Requirement]
}
struct Authority: Codable {
    let scope: Scope
    let proposal: Proposal
    let target: Target
    let intent: Intent
    let enrollment_id, now, expiry: String
}
struct ValidationRequest: Codable {
    let request_id, proposal_id, revision: String
    let target: Target
    let intent: Intent
}
struct Binding: Codable {
    let id, proposal_id, proposal_revision, enrollment_id: String
    let target: Target
    let intent: Intent
    let sources: [Source]
    let requirements: [Requirement]
    let issued_at, expires_at: String
}
struct Validation: Codable {
    let request_id, readiness, reason: String
    let binding: Binding?
}
struct ConfirmRequest: Codable {
    let request_id, binding_id, intent_hash: String
    let target: Target
}
struct Confirmation: Codable {
    let request_id, confirmation_id, binding_id, intent_hash, enrollment_id, confirmed_at, expires_at: String
    let target: Target
}
struct Dispatch: Codable {
    let client_send_id, confirmation_id, binding_id, intent_hash, text: String
    let target: Target
}
struct Receipt: Codable {
    let client_send_id, confirmation_id, binding_id, intent_hash, state, reason, observed_at: String
    let target: Target
    let admission_id, host_receipt_id: String?
    let binding_epoch: Int64
}
struct Status: Codable { let client_send_id: String }
struct Envelope<T: Codable>: Codable {
    let schema_version: Int
    let kind: String
    let scope: Scope
    let data: T
    func matches(_ expected: Scope, _ k: String) -> Bool { schema_version == 1 && scope == expected && kind == k }
}
struct Chain: Codable {
    let validation_request: Envelope<ValidationRequest>
    let validation: Envelope<Validation>
    let confirmation_request: Envelope<ConfirmRequest>
    let confirmation: Envelope<Confirmation>
    let dispatch: Envelope<Dispatch>
    let reservation: Envelope<Receipt>
    let status_request: Envelope<Status>
    let accepted, uncertain: Envelope<Receipt>
}
struct Input: Codable { let authority: Authority; let chain: Chain }
func date(_ value: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: value)
}
func check(_ input: Input) throws {
    let a = input.authority, c = input.chain
    try require(c.validation_request.matches(a.scope, "idea_validation_request"))
    try require(c.validation.matches(a.scope, "idea_validation"))
    try require(c.confirmation_request.matches(a.scope, "confirmation_request"))
    try require(c.confirmation.matches(a.scope, "confirmation_receipt"))
    try require(c.dispatch.matches(a.scope, "dispatch_request"))
    try require(c.reservation.matches(a.scope, "dispatch_receipt"))
    try require(c.status_request.matches(a.scope, "dispatch_status_request"))
    try require(c.accepted.matches(a.scope, "dispatch_receipt"))
    try require(c.uncertain.matches(a.scope, "dispatch_receipt"))
    let v = c.validation_request.data
    guard let b = c.validation.data.binding, let text = b.intent.text, let hash = b.intent.sha256,
          let now = date(a.now), let expires = date(b.expires_at), let issued = date(b.issued_at),
          let confirmationExpires = date(c.confirmation.data.expires_at) else { throw Invalid.contract }
    try require(a.proposal.readiness == "ready" && c.validation.data.readiness == "ready")
    try require(a.proposal.execution_offer.mode == "user_authored" && v.intent.mode == "user_authored" && b.intent.mode == "user_authored")
    try require(sameBytes(v.intent.text, text) && sameBytes(a.intent.text, text) && b.intent.template_id == nil && b.intent.template_revision == nil)
    try require(text.unicodeScalars.count <= 4000 && text.utf8.count <= 8192 && !text.isEmpty)
    try require(try digest(text) == hash)
    try require(v.proposal_id == a.proposal.id && v.revision == a.proposal.revision && b.proposal_id == a.proposal.id && b.proposal_revision == a.proposal.revision)
    try require(v.target == a.target && b.target == a.target && b.target.operation_id == "chat.send")
    try require(b.enrollment_id == a.enrollment_id && b.sources == a.proposal.sources && b.requirements == a.proposal.requirements)
    try require(b.requirements.allSatisfy { ($0.connection_id == nil) == ($0.connection_revision == nil) && ($0.capability_grant_id == nil) == ($0.capability_grant_revision == nil) })
    try require(issued <= now && now < expires && expires.timeIntervalSince(issued) <= 120 && now < confirmationExpires && confirmationExpires <= expires)
    try require(c.validation.data.request_id == v.request_id)
    let cr = c.confirmation_request.data, cf = c.confirmation.data, ds = c.dispatch.data
    try require(cr.binding_id == b.id && cf.binding_id == b.id && ds.binding_id == b.id)
    try require(cr.target == b.target && cf.target == b.target && ds.target == b.target)
    try require(cr.intent_hash == hash && cf.intent_hash == hash && ds.intent_hash == hash && sameBytes(ds.text, text))
    try require(try digest(ds.text) == hash)
    try require(cf.enrollment_id == b.enrollment_id && cf.request_id == cr.request_id && ds.confirmation_id == cf.confirmation_id)
    try require(c.status_request.data.client_send_id == ds.client_send_id)
    for (receipt, expected) in [(c.reservation.data,"reserved"),(c.accepted.data,"accepted"),(c.uncertain.data,"uncertain")] {
        try require(receipt.client_send_id == ds.client_send_id && receipt.confirmation_id == cf.confirmation_id && receipt.binding_id == b.id)
        try require(receipt.target == b.target && receipt.intent_hash == hash && receipt.binding_epoch == a.scope.authorization_epoch && receipt.state == expected)
        try require(receipt.admission_id != nil && (receipt.host_receipt_id != nil) == (expected == "accepted"))
    }
}
do {
    let raw = FileHandle.standardInput.readDataToEndOfFile()
    let input = try JSONDecoder().decode(Input.self, from: raw)
    try check(input)
    print("decoded canonical execution chain")
} catch {
    FileHandle.standardError.write(Data("execution contract rejected\n".utf8))
    exit(1)
}
