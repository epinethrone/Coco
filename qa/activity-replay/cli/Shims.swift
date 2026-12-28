// macOS fallback ONLY (qa/activity-replay/run_cli.sh). Minimal stand-ins for
// app types that live in SwiftUI/UIKit files and are not on the Activity
// replay path (attachments, idea/goal storage, notifications, feed policy).
// Each stub keeps the call sites in HermesChat compiling; none of them is
// exercised by a replay of text-only turns. Not compiled into the app or the
// HermesTests bundle.
import Foundation

// DebugHarness.swift derives this from launch arguments; a replay is never
// the UI harness.
let uiHarnessActive: Bool = false

// Copied from Chat.swift (RequestCard.title(for:)), the only member HermesChat
// uses from that SwiftUI view.
enum RequestCard {
    static func title(for request: PendingRequest) -> String {
        switch request.kind {
        case .approval:
            return request.command != nil ? "Allow Hermes to run this command?" : "Allow Hermes to do this?"
        case .clarify:
            guard !request.questions.isEmpty else { return "Hermes has a question" }
            return request.questions[min(request.answeredCount, request.questions.count - 1)].text
        case .credential:
            switch request.credentialKind {
            case "sudo": return "Hermes needs your Mac password"
            case "vault.unlock_prompt": return "Hermes needs your vault password"
            case "vault.code": return "Hermes needs a verification code"
            case "vault.save_login": return "Hermes wants to save a login"
            case "secret": return "Hermes needs a secret value"
            default: return "Hermes needs a value"
            }
        }
    }
}

final class AttachmentImages {
    static let shared = AttachmentImages()
    var fetchResult: ((AttachmentScope, String) async -> AttachmentReadResult)?
    var fetchFile: ((AttachmentScope, String) async -> Data?)?
    func purge() {}
    func remember(_ data: Data, for key: AttachmentKey) {}
    func evict(_ key: AttachmentKey) {}
    static let localPrefix = "local-attachment:"
    static func data(fromDataURL url: String) -> Data? { nil }
}

final class FeedDisk {
    static let shared = FeedDisk()
    func removeServer(_ address: String) throws {}
}

final class IdeaDisk {
    static let shared = IdeaDisk()
    func removeServer(_ address: String) throws {}
    func profileLifecycleBlocker(server: StoredHermesServer, profile: String) -> String? { nil }
}

final class GoalDisk {
    static let shared = GoalDisk()
    func removeServer(_ address: String) throws {}
    func profileLifecycleBlocker(server: StoredHermesServer, profile: String) -> String? { nil }
}

enum FeedContextPolicy {
    static func validID(_ id: String) -> Bool { !id.isEmpty }
}

enum CocoNotificationSettings {
    static func completedReply(_ id: UUID?) {}
}

enum ChatText {
    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

// Personalization reads (Feed) are not on the replay path.
enum PersonalizationWireError: Error, Equatable {
    case notEnrolled, transport
    case host(code: String, retryAfter: TimeInterval?)
}

enum PersonalizationWire { static let maxPageBytes = 1 << 20 }

enum PersonalizationSignature {
    static func permitsRead(_ url: URL, on base: URL) -> Bool { false }
    static func outboundHeaders(_ headers: [(String, String)]) throws -> [(String, String)] { headers }
}

final class PersonalizationURLSessionTransport: NSObject, URLSessionTaskDelegate {}

// Curated ideas only gate outgoing idea review; replays send plain text.
struct Idea {
    var id: String
    var prompt: String
    var title: String
    var excerpt: String
    var emoji: String
    static let catalog: [Idea] = []
}

// DataControls.swift (excluded: profile import/export) owns this helper.
enum LocalDataHygiene {
    static func protectDiagnosticFile(_ url: URL) {}
}
