import Foundation

// Minimal stand-ins for the two app types the extracted record core reads.
// Only the fields `PersonalizationEnrollmentRecord.verified(for:now:)` uses.
struct StoredHermesServer: Equatable {
    var address: String
    var installID: String?
}

struct CocoSettingsScope: Equatable {
    let server: StoredHermesServer
    let profile: String
}
