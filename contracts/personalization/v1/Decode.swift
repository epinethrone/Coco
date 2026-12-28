import Foundation

// Standalone synthetic consumer. Not the production transport or cache.
enum ContractFailure: Error { case invalid }
struct Scope: Codable, Equatable {
    let installation_id, principal_id, profile_id, scope_id: String
    let authorization_epoch: Int64
}
struct Evidence: Codable {
    let source_id, record_id, revision, grant_id, grant_revision: String
    var valid: Bool { [source_id,record_id,revision,grant_id,grant_revision].allSatisfy(validID) }
}
func validID(_ value: String) -> Bool {
    value.range(of: "^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\\z", options: .regularExpression) != nil
}
func categoryOK(_ value: String) -> Bool {
    value.range(of: "^[a-z][a-z0-9_]{0,63}\\z", options: .regularExpression) != nil
}
func bounded(_ value: String, _ max: Int) -> Bool {
    !value.isEmpty && value.unicodeScalars.count <= max &&
    !value.unicodeScalars.contains { $0.value < 32 && $0.value != 9 && $0.value != 10 }
}
struct Post: Codable {
    let id, revision, edition_id, category, title, body, why, semantic_key: String
    let sources: [Evidence]
    let preview_ids: [String]
    let offline_display_allowed: Bool
    var valid: Bool {
        [id,revision,edition_id,semantic_key].allSatisfy(validID) && categoryOK(category) &&
        bounded(title,160) && bounded(body,8000) && bounded(why,1000) &&
        (1...24).contains(sources.count) && sources.allSatisfy { $0.valid } &&
        preview_ids.count <= 8 && preview_ids.allSatisfy(validID)
    }
}
struct Edition: Codable {
    let id, revision, slot_key, kind, timezone, inference_mode, provider_id, model_id, generation_run_id: String
    let post_ids: [String]
    var valid: Bool {
        [id,revision,slot_key,provider_id,model_id,generation_run_id].allSatisfy(validID) && ["local","remote"].contains(inference_mode) &&
        ["morning","midday","evening","event","manual"].contains(kind) &&
        TimeZone(identifier: timezone) != nil && (1...8).contains(post_ids.count) &&
        post_ids.allSatisfy(validID)
    }
}
enum Readiness: String, Codable { case ready, needs_info, needs_authorization, blocked }
struct Deliverable: Codable { let title, description: String }
struct Requirement: Codable {
    let capability_id, revision, operation_id: String
    let connection_id, connection_revision, capability_grant_id, capability_grant_revision: String?
}
struct ExecutionOffer: Codable {
    let mode: String
    let template_id, template_revision: String?
    var valid: Bool {
        if mode == "reviewed_template" { return template_id.map(validID) == true && template_revision.map(validID) == true }
        return ["user_authored","unavailable"].contains(mode) && template_id == nil && template_revision == nil
    }
}
struct Idea: Codable {
    let id, revision, category, title, summary, detail, suitability, outcome, semantic_key, readiness_reason: String
    let execution_offer: ExecutionOffer
    let inference_mode, provider_id, model_id, generation_run_id: String
    let sources: [Evidence]
    let preview_ids, missing_information: [String]
    let offline_display_allowed: Bool
    let requirements: [Requirement]
    let deliverables: [Deliverable]
    let readiness: Readiness
    var valid: Bool {
        [id,revision,semantic_key,provider_id,model_id,generation_run_id].allSatisfy(validID) && ["local","remote"].contains(inference_mode) && categoryOK(category) &&
        bounded(title,160) && bounded(summary,600) && bounded(detail,2000) &&
        bounded(suitability,1000) && bounded(outcome,1000) && execution_offer.valid &&
        (1...24).contains(sources.count) && sources.allSatisfy { $0.valid } &&
        (1...12).contains(deliverables.count) && deliverables.allSatisfy { bounded($0.title,160) && bounded($0.description,600) } &&
        requirements.count <= 24 && requirements.allSatisfy { validID($0.capability_id) && validID($0.revision) && validID($0.operation_id) && [$0.connection_id,$0.connection_revision,$0.capability_grant_id,$0.capability_grant_revision].compactMap{$0}.allSatisfy(validID) && ($0.connection_id == nil) == ($0.connection_revision == nil) && ($0.capability_grant_id == nil) == ($0.capability_grant_revision == nil) } &&
        missing_information.count <= 12 && missing_information.allSatisfy { bounded($0,400) } &&
        preview_ids.count <= 8 && preview_ids.allSatisfy(validID)
    }
}
struct Coverage: Codable {
    let id, revision, category, status, reason: String
    let source_id: String?
    let exists, configured, authorized, readable: Bool?
    let retrieved_count, indexed_count, contributed_count: Int64?
    var valid: Bool {
        [id,revision].allSatisfy(validID) && categoryOK(category) &&
        ["unchecked","ready","empty","excluded","unavailable","partial","transient_error","permanent_error","revoked","expired"].contains(status) &&
        [retrieved_count,indexed_count,contributed_count].compactMap{$0}.allSatisfy{ (0...9007199254740991).contains($0) }
    }
}
struct Tombstone: Codable {
    let entity_kind, id, revision, reason: String
    var valid: Bool {
        validID(id) && validID(revision) &&
        ["feed_edition","feed_post","idea_proposal","coverage","preview","capability","source","record","grant","generation_status","personalization_settings","feedback_state"].contains(entity_kind) &&
        ["deleted","revoked","expired","superseded","disabled"].contains(reason)
    }
}
struct Change: Decodable {
    let sequence, transaction_end_sequence: Int64
    let transaction_id: String
    let category: String?
    enum Keys: String, CodingKey { case sequence, operation, entity_kind, entity, transaction_id, transaction_end_sequence }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        sequence = try c.decode(Int64.self,forKey:.sequence)
        transaction_id = try c.decode(String.self,forKey:.transaction_id)
        transaction_end_sequence = try c.decode(Int64.self,forKey:.transaction_end_sequence)
        guard validID(transaction_id), transaction_end_sequence >= sequence, transaction_end_sequence <= 9007199254740991 else { throw ContractFailure.invalid }
        let operation = try c.decode(String.self,forKey:.operation)
        let kind = try c.decode(String.self,forKey:.entity_kind)
        var valid = false
        var token: String?
        switch (operation,kind) {
        case ("upsert","feed_edition"): valid = try c.decode(Edition.self,forKey:.entity).valid
        case ("upsert","feed_post"):
            let p = try c.decode(Post.self,forKey:.entity); valid = p.valid; token = p.category
        case ("upsert","idea_proposal"):
            let p = try c.decode(Idea.self,forKey:.entity); valid = p.valid; token = p.category
        case ("upsert","coverage"):
            let p = try c.decode(Coverage.self,forKey:.entity); valid = p.valid; token = p.category
        case ("remove","tombstone"): valid = try c.decode(Tombstone.self,forKey:.entity).valid
        default: throw ContractFailure.invalid // sample consumer supports only exercised entities
        }
        guard valid else { throw ContractFailure.invalid }
        category = token
    }
}
struct Page: Decodable {
    let mode: String
    let base_watermark, end_watermark, complete_watermark, pinned_watermark: Int64
    let cursor, snapshot_id: String?
    let has_more: Bool
    let changes: [Change]
    let generated_at, lease_expires_at: String
}
struct Envelope: Decodable {
    let schema_version: Int
    let kind: String
    let scope: Scope
    let data: Page
}
func validate(_ raw: Data) throws -> Envelope {
    guard raw.count <= 512*1024 else { throw ContractFailure.invalid }
    let expected = Scope(installation_id:"install-a",principal_id:"principal-a",profile_id:"profile-a",scope_id:"scope-a",authorization_epoch:3)
    let e = try JSONDecoder().decode(Envelope.self,from:raw)
    let p = e.data
    guard e.schema_version == 1, e.kind == "sync_page", e.scope == expected,
          p.mode == "delta", p.base_watermark == 0,
          (p.base_watermark...9007199254740991).contains(p.end_watermark),
          (0...p.end_watermark).contains(p.complete_watermark),
          (p.end_watermark...9007199254740991).contains(p.pinned_watermark),
          p.changes.count <= 50, p.has_more == (p.cursor != nil) else { throw ContractFailure.invalid }
    var prior = p.base_watermark
    var openID: String? = nil
    var openEnd: Int64 = 0
    var seen = Set<String>()
    for change in p.changes {
        guard change.sequence > prior, change.sequence <= p.end_watermark else { throw ContractFailure.invalid }
        if let existing = openID, change.sequence <= openEnd {
            guard change.transaction_id == existing, change.transaction_end_sequence == openEnd else { throw ContractFailure.invalid }
        } else {
            guard seen.insert(change.transaction_id).inserted else { throw ContractFailure.invalid }
            openID = change.transaction_id; openEnd = change.transaction_end_sequence
        }
        prior = change.sequence
    }
    if !p.has_more { guard p.complete_watermark == p.pinned_watermark, p.end_watermark == p.pinned_watermark, openEnd <= p.complete_watermark else { throw ContractFailure.invalid } }
    return e
}
do {
    let raw = FileHandle.standardInput.readDataToEndOfFile()
    let e = try validate(raw)
    guard e.data.changes.contains(where: { $0.category == "future_source_kind" }) else { throw ContractFailure.invalid }
    print("decoded canonical delta with unknown category: \(e.data.changes.count) changes")
} catch {
    FileHandle.standardError.write(Data("contract rejected\n".utf8))
    exit(1)
}
