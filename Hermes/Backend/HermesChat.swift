import Foundation

/// The conversation with the real Hermes: attach, history,
/// sending, and the streamed turn — wired onto the app's
/// own message list and presence record, so nothing about
/// the surface changes, only where the words come from.
///
/// The protocol follows Hermex's conversation discipline
/// (MIT, adapted): the stored key names a session forever,
/// the runtime id names it for this run of the host and is
/// never stored; a turn ends in two phases — message.complete
/// records the ending, and the turn finishes when
/// session.info reports the host no longer running.
/// Deliberate simplification, recorded: on a dropped socket
/// this client re-reads the transcript from REST instead of
/// replaying the event ring — the visible history can then
/// neither duplicate nor gap, which is what matters here.
///
/// Dialect fact, proven against the real host: the canonical
/// gateway refuses `close_on_disconnect` in session.resume
/// with 4001 invalid_params (data.fields names it) — never
/// send it. And the app chat is the app's OWN gui session
/// (its key is remembered; a forgotten key falls through to
/// a fresh session), never the user's most recent session:
/// that one belongs to whatever surface made it.
/// One row of the host's session list, for the side panel.
struct HermesSessionRow: Identifiable {
    let id: String
    let title: String
    let source: String
    let messageCount: Int
    let lastActive: Date?
    let isActive: Bool
    let pinned: Bool
    /// The host's read mark (a reply the reader has not seen), not activity.
    var unread = false
}

/// A navigation hint, not an answerable request card or a permission grant.
/// Only the original conversation's normal resume can supply answer authority.
struct ParkedApprovalNotice: Identifiable, Equatable {
    enum State: Equatable { case waiting, unconfirmed, settled }
    let id: UUID
    let target: OutgoingTarget
    let runtime: String
    let authority: UUID?
    let promptID: String
    let envelopeID: String
    let generation: Int?
    var summary: String
    var permissionTarget: PermissionTarget?
    var state: State
}

/// Keep a bounded, session-owned observation ledger. Settled observations
/// act as tombstones against delayed duplicate requests on a parked socket.
struct ParkedApprovalBook: Equatable {
    private(set) var notices: [ParkedApprovalNotice] = []
    static let capacity = 100

    mutating func observe(target: OutgoingTarget, runtime: String, authority: UUID?,
                          envelope: String, prompt: String, generation: Int?,
                          summary: String, permissionTarget: PermissionTarget?,
                          confirmed: Bool) {
        guard !runtime.isEmpty, !prompt.isEmpty, !envelope.isEmpty else { return }
        let sameScope: (ParkedApprovalNotice) -> Bool = {
            $0.target == target && $0.runtime == runtime && $0.authority == authority && $0.promptID == prompt
        }
        if let generation, notices.contains(where: {
            sameScope($0) && ($0.generation ?? Int.min) > generation
        }) { return }
        if let index = notices.firstIndex(where: { sameScope($0) && $0.generation == generation }) {
            guard notices[index].state != .settled else { return }
            notices[index].summary = String(summary.prefix(160))
            notices[index].permissionTarget = permissionTarget
            if confirmed { notices[index].state = .waiting }
            return
        }
        if let generation {
            for index in notices.indices where sameScope(notices[index])
                && (notices[index].generation ?? Int.min) < generation {
                if notices[index].state != .settled { notices[index].state = .unconfirmed }
            }
        }
        if notices.count >= Self.capacity {
            if let index = notices.firstIndex(where: { $0.state == .settled }) {
                notices.remove(at: index)
            } else if let index = notices.firstIndex(where: { $0.state == .unconfirmed }) {
                notices.remove(at: index)
            } else {
                // Do not silently displace an existing confirmed wait.
                return
            }
        }
        notices.append(ParkedApprovalNotice(id: UUID(), target: target, runtime: runtime,
            authority: authority, promptID: prompt, envelopeID: envelope, generation: generation,
            summary: String(summary.prefix(160)), permissionTarget: permissionTarget,
            state: confirmed ? .waiting : .unconfirmed))
    }

    mutating func receiveRequest(_ frame: [String: Any], target: OutgoingTarget,
                                 runtime: String, authority: UUID?, canonical: Bool) {
        guard frame["method"] as? String == "approval",
              let envelope = frame["id"] as? String,
              let params = frame["params"] as? [String: Any] else { return }
        let session = params["session_id"] as? String
        guard session == nil || session == runtime else { return }
        if let profile = params["profile"] as? String, profile != target.profile { return }
        let generation = params["execution_generation"] as? Int ?? frame["execution_generation"] as? Int
        // Canonical broadcast requests must carry exact runtime/generation.
        // Unscoped legacy server frames can be recovery hints, not live proof.
        if canonical && (session != runtime || generation == nil) { return }
        observe(target: target, runtime: runtime, authority: authority, envelope: envelope,
                prompt: params["request_id"] as? String ?? envelope, generation: generation,
                summary: params["description"] as? String ?? "Hermes requested approval.",
                permissionTarget: PermissionTarget.from(params: params), confirmed: session == runtime)
    }

    mutating func receiveEvent(_ event: [String: Any], target: OutgoingTarget,
                               runtime: String, authority: UUID?, canonical: Bool) {
        guard let type = event["type"] as? String,
              let payload = event["payload"] as? [String: Any] else { return }
        let session = event["session_id"] as? String
        let payloadSession = payload["session_id"] as? String
        let stored = payload["stored_session_id"] as? String
        guard (session == nil || session == runtime),
              (payloadSession == nil || payloadSession == runtime),
              (stored == nil || stored == target.sessionKey),
              session == runtime || payloadSession == runtime || stored == target.sessionKey else { return }
        if let profile = payload["profile"] as? String, profile != target.profile { return }
        switch type {
        case "approval.request":
            guard canonical, session == runtime || payloadSession == runtime,
                  let id = payload["prompt_id"] as? String,
                  payload["kind"] as? String == "approval",
                  let generation = payload["execution_generation"] as? Int else { return }
            observe(target: target, runtime: runtime, authority: authority, envelope: id,
                    prompt: id, generation: generation,
                    summary: payload["description"] as? String ?? "Hermes requested approval.",
                    permissionTarget: PermissionTarget.from(params: payload), confirmed: true)
        case "approval.settled", "approval.cancelled", "request.cancel":
            let generation = payload["execution_generation"] as? Int
            let ids: [String]
            if type == "approval.cancelled" {
                guard let requestIDs = payload["request_ids"] as? [String] else { return }
                ids = requestIDs
            } else {
                guard let id = payload[type == "request.cancel" ? "id" : "prompt_id"] as? String else { return }
                if canonical && type == "approval.settled" && generation == nil { return }
                ids = [id]
            }
            for index in notices.indices {
                let item = notices[index]
                guard item.target == target, item.runtime == runtime, item.authority == authority,
                      (generation == nil || item.generation == generation),
                      ids.contains(item.promptID) || ids.contains(item.envelopeID) else { continue }
                notices[index].state = .settled
            }
        default: break
        }
    }

    mutating func loseSocket(conversation: String) {
        for index in notices.indices where notices[index].target.conversation == conversation
            && notices[index].state == .waiting {
            notices[index].state = .unconfirmed
        }
    }

    mutating func remove(conversation: String) {
        notices.removeAll { $0.target.conversation == conversation }
    }
}

@MainActor
final class HermesChat: ObservableObject {
    @Published private(set) var attached = false {
        didSet { presence?.chatAttached = attached || (gateway.isOpen && pendingDetach != nil) }
    }
    /// The host's sessions, most recent first (panel list).
    @Published var sessions: [HermesSessionRow] = []
    /// What the last read of the host's session list came to, so an empty
    /// list can say why instead of looking like "no chats".
    @Published private(set) var sessionsStatus: SessionsStatus = .idle
    private var sessionListTask: Task<Void, Never>?
    private var sessionListRequest = UUID()
    /// The stored key of the session the chat is showing.
    @Published private(set) var currentKey: String?
    @Published private(set) var currentModel: String?
    // Models belong to conversations, not to the socket used to attach them.
    private var knownModels: [String: String] = [:]

    var composerPlaceholder: String {
        guard let currentModel, !currentModel.isEmpty else { return "Message" }
        let label = ModelOptions.label(for: currentModel)
        let name = label.hasPrefix("Claude ") ? String(label.dropFirst("Claude ".count)) : label
        return "Message \(name)"
    }
    @Published private(set) var isStreaming = false
    /// The chat view's narrow update counter. It is not published on the
    /// store, so only ChatView observes a streamed commit.
    private var streamPulse: StreamPulse?

    private weak var connection: HermesConnection?
    private weak var presence: PresenceStore?
    private var onAppend: ((ChatMessage) -> Void)?
    private var onUpdate: ((UUID, (inout ChatMessage) -> Void) -> Void)?
    private var onReplaceAll: (([ChatMessage]) -> Void)?
    private var onRemove: ((UUID) -> Void)?
    private var provideMessages: (() -> [ChatMessage])?

    private var gateway: HermesGateway
    private let makeGateway: @MainActor () -> HermesGateway
    let cache: ConversationCache
    /// Pre-submit failure evidence and receipt projections. In memory only.
    let reliability = ChatReliabilityCoordinator()
    /// The conversation whose rows are on screen, as a cache id
    /// (server, profile, session).
    private var shownOwner: ConversationOwner?
    private var shownProfile: String?
    var shownID: String? {
        didSet {
            let previousOwner = shownOwner
            let previousProfile = shownProfile
            shownOwner = shownID == nil ? nil : connection?.server.map(ConversationOwner.init)
            shownProfile = shownID == nil ? nil : connection?.server?.profileName
            if oldValue != shownID || previousOwner != shownOwner || previousProfile != shownProfile {
                localSaveTask?.cancel()
                localSaveTask = nil
                lastLocalSave = .distantPast
            }
        }
    }
    private var localSaveTask: Task<Void, Never>?
    private var lastLocalSave = Date.distantPast
    /// Where the reader had got to and what was half written, handed in by
    /// the chat view so a switch can keep them with the conversation.
    var readingProvider: (() -> ReadingPosition?)?
    var draftProvider: (() -> String?)?
    /// Bumped when the screen moves to another conversation; the view puts
    /// the reading position and the draft back.
    struct ViewRestore: Equatable { var token = UUID(); var reading: ReadingPosition?; var draft: String? }
    @Published private(set) var viewRestore: ViewRestore?

    @Published private var composerDrafts = ComposerAttachmentDrafts()

    var draftAttachmentHandle: ComposerDraftHandle? {
        guard let server = connection?.server, shownOwner == ConversationOwner(server),
              shownProfile == server.profileName,
              let shownID, let scope = ComposerDraftScope(server: server, conversation: shownID) else { return nil }
        return ComposerDraftHandle(scope: scope, restoreToken: viewRestore?.token)
    }

    func draftAttachments(for handle: ComposerDraftHandle?) -> [ComposerAttachment] {
        guard let handle, handle == draftAttachmentHandle else { return [] }
        return composerDrafts.items(in: handle.scope)
    }

    @discardableResult
    func replaceDraftAttachments(_ items: [ComposerAttachment], for handle: ComposerDraftHandle?) -> Bool {
        guard let handle, handle == draftAttachmentHandle else { return false }
        if items == composerDrafts.items(in: handle.scope) { return true }
        var next = composerDrafts
        guard next.replace(items, in: handle.scope) else { return false }
        composerDrafts = next
        return true
    }

    /// Keep the bytes when the outbox refuses a write. A successful durable
    /// enqueue consumes only this exact draft, never another chat's draft.
    func enqueueComposerDraft(_ message: ChatMessage, text: String, attachments: [ComposerAttachment],
                              handle: ComposerDraftHandle?) -> Bool {
        guard handle == draftAttachmentHandle, attachments == draftAttachments(for: handle) else {
            sessionNotice = "The conversation changed. Your draft has not been cleared."
            return false
        }
        guard enqueueOutgoing(message, text: text, attachments: attachments) else { return false }
        if let handle { composerDrafts.remove(handle.scope) }
        return true
    }
    /// Turns still running in conversations the reader has left. Each keeps
    /// its own connection open so the host keeps reporting.
    var backgroundRuns: [String: BackgroundRun] = [:]
    private var backgroundGateways: [String: HermesGateway] = [:]
    @Published private var parkedApprovalBook = ParkedApprovalBook()
    private var approvalRecoveryTarget: OutgoingTarget?
    private struct ApprovalRecoveryUnavailable: Error {}

    /// Only the configured account and profile may see these hints. Keep
    /// cached/disconnected observations visibly distinct from live waits.
    var parkedApprovals: [ParkedApprovalNotice] {
        guard let server = connection?.server else { return [] }
        let visibleNotices: [ParkedApprovalNotice] = parkedApprovalBook.notices.compactMap { item in
            guard item.state != .settled, item.target.matchesOriginalProfile(server),
                  !(attached && item.target.conversation == shownID) else { return nil }
            var visible = item
            if connection?.state != .connected || connection?.authenticationGeneration != item.authority
                || backgroundGateways[item.target.conversation]?.isOpen != true {
                visible.state = .unconfirmed
            }
            return visible
        }
        return Array(visibleNotices.reversed())
    }

    var parkedApprovalCount: Int { parkedApprovals.filter { $0.state == .waiting }.count }

    func approvalConversationTitle(_ item: ParkedApprovalNotice) -> String {
        guard let key = item.target.sessionKey else { return "Original conversation" }
        if key == mainKey { return "Main Chat" }
        return sessions.first(where: { $0.id == key })?.title ?? "Another conversation"
    }

    @discardableResult
    func openParkedApproval(_ item: ParkedApprovalNotice) -> Bool {
        guard let current = parkedApprovals.first(where: { $0.id == item.id }),
              current.target == item.target, let key = current.target.sessionKey,
              let server = connection?.server, current.target.matchesOriginalProfile(server) else { return false }
        if shownID == current.target.conversation && shownOwner == ConversationOwner(server) {
            // Cancel an earlier attempt which did not capture this explicit
            // recovery target, so it cannot fall through to a fresh session.
            detach()
            approvalRecoveryTarget = current.target
            attach()
        } else {
            guard key != storedKey else { return false }
            switchSession(to: key, approvalRecovery: current.target)
        }
        return true
    }

    private func loseParkedApprovals(_ id: String) {
        var next = parkedApprovalBook
        next.loseSocket(conversation: id)
        if next != parkedApprovalBook { parkedApprovalBook = next }
    }

    private func forgetParkedApprovals(_ id: String) {
        var next = parkedApprovalBook
        next.remove(conversation: id)
        if next != parkedApprovalBook { parkedApprovalBook = next }
    }

    private var backgroundSweep: Task<Void, Never>?
    private var resumedRun: BackgroundRun?

#if DEBUG
    /// Content-free timing for the turn in flight (see LatencyTrace).
    private var latency: TurnLatency?
#endif
    private var adoptedToolIDs: Set<String> = []
    static let maxBackgroundRuns = 3
    private var profile: String { connection?.currentProfile ?? "default" }
    var runtimeID: String?
    var storedKey: String?
    private var generation: Int?
    private var attachTask: Task<Void, Never>?
    private var recovering = false

    /// The namespace attachments in the shown conversation are cached and
    /// fetched under: the server, the profile and the runtime session. It
    /// is captured per row when the row is built, so a switch later cannot
    /// retarget an in-flight request or a cache entry.
    var attachmentScope: AttachmentScope {
        AttachmentScope(server: connection?.server?.address ?? "",
                        profile: connection?.currentProfile ?? "default",
                        session: runtimeID ?? "",
                        username: connection?.server?.username, installID: connection?.server?.installID)
    }

    @Published private(set) var streamingMessageID: UUID?
    /// Children the host has delegated work to in this conversation.
    /// Kept apart from the turn's own outcome: a parent can finish
    /// plainly while a child failed, and the reverse.
    @Published private(set) var delegation = DelegationLedger()
    private var lastAnchorID: UUID?
    /// True between a submit and the host's message.start:
    /// the empty card is already on screen (with the typing
    /// dots), and the start event adopts it instead of
    /// finishing it and opening a second one.
    private var placeholderPending = false
    private var turnActivityID: UUID?
    private var turnPrompt = ""
    /// The streaming message's text as it accumulates,
    /// mirrored locally so the finish can judge the card:
    /// words, or an empty husk to take back out.
    private var streamingText = ""
    /// What this turn has already put in front of him, by segment: the rules
    /// that keep a reply on screen once and send progress remarks to Activity.
    private var ledger = TurnLedger()
    /// When the current turn's log entry opened, and the
    /// newest finished message text of the run — the entry
    /// is completed with them when the run ends.
    private var turnStartedAt: Date?
    /// How the run ended, when it did not simply finish:
    /// "Stopped", "Failed". Read when the entry is closed.
    private var runOutcome: String?
    /// The interruption came from this client leaving, not from the
    /// host reporting the turn stopped: the entry reads "Interrupted",
    /// not "Stopped".
    private var detachInterrupted = false
    private var toolsInFlight: [String: String] = [:]
    /// What the status line is made from.
    private var liveTools: [LiveTool] = []
    private var statusBase: LiveStatus.Base = .none
    private var stopping = false
    private var hold = StatusHold()
    private var holdTask: Task<Void, Never>?
    /// Pill timing evidence, kept only for choosing the line (see
    /// `currentStatusLine`). When each visible call started, the agent's
    /// current phase and when it changed, the line shown for the call that
    /// just finished (held through the pause before the next call), and the
    /// check that confirms a mid-turn `running: false`.
    private var toolStartedAt: [String: ContinuousClock.Instant] = [:]
    private var trackedPhase: String?
    private var phaseChangedAt: ContinuousClock.Instant?
    private var gapLine: String?
    private var gapLineSince: ContinuousClock.Instant?
    private var gapTask: Task<Void, Never>?
    private var batchLine: String?
    private var batchLineIsLead = false
    private var batchLeadID: String?
    private var batchBegan: ContinuousClock.Instant?
    private var endCheckTask: Task<Void, Never>?
    /// Calls the attach-time event replay left open, adopted when the run is.
    private var replayOpenTools: [LiveTool] = []
    /// How long the agent's phase may stand without being rewritten before a
    /// later, clearly named call replaces it. The reference never overrides
    /// the agent's line; this only stops one it forgot to update from
    /// describing work that ended long ago.
    static let phaseStale: TimeInterval = 20.0
    /// `phaseStale` for this chat; tests shorten it.
    var phaseStaleAfter: TimeInterval = HermesChat.phaseStale
    /// Calls that start this close together, while the first is still open,
    /// were issued together.
    static let batchWindow: TimeInterval = 1.0
    /// How long the last operation's line may stand in the pause after it
    /// finished, before the pill says "Thinking". In the ten replayed real
    /// sessions that pause had a median of 6.0 s, so 12 s covers an ordinary
    /// one without naming an old call through a long silence. The line changes
    /// when the work changes, not once more every time a call returns.
    static let operationHold: TimeInterval = 12.0
    /// A `running: false` while the record says the turn runs is checked:
    /// any further frame of the turn proves it alive; silence this long ends
    /// it, so a lost `message.complete` cannot leave the pill working.
    static let endConfirmGrace: TimeInterval = 5.0
    /// Phone-side interpretation for the Activity title and an ambiguous step.
    lazy var workNarration: WorkNarrationWriter? = {
        OnDeviceWorkNarrationWriter.isAvailable ? OnDeviceWorkNarrationWriter() : nil
    }()
    /// Narration requests already running, keyed by what they would land on,
    /// so repeated events cannot stampede the on-device writer.
    private var narrationInFlight: Set<String> = []
    /// Narration decisions already written to the temporary diagnostics
    /// log, so repeated sweeps of the same record log each call once.
    /// The agent's in-progress todo, as a status line.
    private var taskLine: String?
    private var taskGoal: String?
    #if DEBUG
    private var lastProvenance = ""
    #endif
    /// Envelope ids the host replayed during the current
    /// attach: a carried card it did not replay is stale.
    private var replayedEnvelopes: Set<String> = []
    private var collectingReplays = false
    private struct TurnEnding {
        var status: String
        var text: String?
        /// The host's own word that `text` is a response this turn already
        /// delivered (`response_reused`, `response_previewed`).
        var redelivered = false
        var rowID: String? = nil
    }
    private var pendingEnding: TurnEnding?
    /// Set when the closing frame says the turn failed and kept no answer: what
    /// the host gave as the cause. `finishTurn` turns it into the turn's closing line.
    private var pendingFailure: PendingFailure?
    /// A tool was seen starting in this turn. Its activity may not have a
    /// step yet (it is still running), so the retry decision keeps this
    /// apart from the finished steps in the record.
    private var sawToolEvent = false
    private struct PendingFailure { var cause: String? }
    private var sessionRunning = false
    /// The host said, in the resume reply, that work is going on; shown at
    /// once, before the transcript is laid out.
    private var attachedRunning = false
    /// A reply ending is not yet the run ending: the host may start the next
    /// turn of the same piece of work (a follow-up, a finished delegation)
    /// a moment later, and the avatar must not drop to idle in between.
    private var runEndTask: Task<Void, Never>?
    static let runEndGrace: TimeInterval = 3

    /// Chats whose turn is still running while another is on screen, so the
    /// chat list can say so. Never read as this chat's own activity.
    @Published private(set) var runningElsewhere: Set<String> = []

    /// This profile's canonical Main Chat on the host: the hidden session
    /// titled "Bot Chat" (its lineage tip when it was compacted), and the
    /// root id the host's registry names it by.
    @Published private(set) var mainKey: String?
    @Published private(set) var mainUnread = false
    /// Chats with a delete or archive on its way, and the last refusal.
    @Published private(set) var pendingSessions: Set<String> = []
    private var pendingMutationTokens: [String: UUID] = [:]

    private func reserveMutation(_ key: String) -> UUID {
        let token = UUID()
        pendingMutationTokens[key] = token
        pendingSessions.insert(key)
        return token
    }

    private func releaseMutation(_ key: String, token: UUID) {
        guard pendingMutationTokens[key] == token else { return }
        pendingMutationTokens[key] = nil
        pendingSessions.remove(key)
    }
    @Published var sessionNotice: String?
    /// Activity restored from what the phone knew, before the host has
    /// confirmed it. Cleared by the host's answer or after a short wait.
    @Published private(set) var activityUnconfirmed = false
    private var previewTask: Task<Void, Never>?
    private var mainRoot: String?
    /// The next fresh session is the Main Chat itself (none exists yet).
    private var createAsMain = false
    nonisolated static let mainChatTitle = "Bot Chat"

    /// Running means the host's own sign of live work on that row, a turn
    /// parked here, or this chat's own streaming. Unread is separate.
    func isRunning(_ row: HermesSessionRow) -> Bool {
        row.isActive || runningElsewhere.contains(row.id) || (row.id == currentKey && isStreaming)
    }
    var isMainRunning: Bool {
        guard let key = mainKey else { return false }
        return runningElsewhere.contains(key) || (isMainChat(currentKey) && isStreaming)
    }

    func isMainChat(_ key: String?) -> Bool {
        guard let key else { return false }
        return key == mainKey || key == mainRoot
    }

    /// The gateway is injectable so tests can stand in for the
    /// host; the app always uses the real one.
    init(gateway: HermesGateway? = nil, cache: ConversationCache = .shared,
         makeGateway: @escaping @MainActor () -> HermesGateway = { HermesGateway() }) {
        let gateway = gateway ?? makeGateway()
        self.gateway = gateway
        self.makeGateway = makeGateway
        self.cache = cache
        wire(gateway)
    }

    private func wire(_ gateway: HermesGateway) {
        gateway.onEvent = { [weak self] event in self?.handleEvent(event) }
        gateway.onServerRequest = { [weak self] frame in self?.handleServerRequest(frame) }
        gateway.onClose = { [weak self] _ in self?.handleSocketClose() }
    }

    func configure(connection: HermesConnection, presence: PresenceStore,
                   append: @escaping (ChatMessage) -> Void,
                   update: @escaping (UUID, (inout ChatMessage) -> Void) -> Void,
                   replaceAll: @escaping ([ChatMessage]) -> Void,
                   remove: @escaping (UUID) -> Void,
                   provide: @escaping () -> [ChatMessage]) {
        self.connection = connection
        self.presence = presence
        AttachmentImages.shared.fetchResult = { [weak self] scope, path in
            guard let self else { return .unavailable }
            return await self.attachmentRead(at: path, scope: scope)
        }
        AttachmentImages.shared.fetchFile = { [weak self] scope, path in
            guard let self else { return nil }
            return await self.fileData(at: path, scope: scope)
        }
        provideMessages = provide
        // Both approval surfaces consume the same transcript projection.
        // Publish immediately after a request changes, not on a later
        // SwiftUI render pass. Ordinary streaming text avoids this work.
        onAppend = { [weak self] message in
            append(message)
            if message.request != nil { self?.syncOpenRequests() }
        }
        onUpdate = { [weak self] id, mutation in
            var requestChanged = false
            update(id) { message in
                let before = message.request
                let text = message.text
                mutation(&message)
                requestChanged = before != message.request || (message.request != nil && message.text != text)
            }
            if requestChanged { self?.syncOpenRequests() }
        }
        onReplaceAll = { [weak self] messages in
            replaceAll(messages)
            self?.syncOpenRequests()
        }
        onRemove = { [weak self] id in
            let wasOpen = self?.presence?.openRequests.contains(where: { $0.messageID == id }) == true
            remove(id)
            if wasOpen { self?.syncOpenRequests() }
        }
        if let server = connection.server, let last = cache.lastID,
           last.hasPrefix(server.address + "|" + server.profileName + "|") {
            shownID = last
            let cached = cache.load(last, owner: ConversationOwner(server))
            viewRestore = ViewRestore(reading: cached?.reading, draft: cached?.draft)
        } else if connection.server != nil {
            shownID = nil
        }
        syncOpenRequests()
        restoreOutgoing()
    }

    private func syncOpenRequests() {
        guard let presence, let messages = provideMessages?() else { return }
        let open = OpenRequest.from(messages)
        if presence.openRequests != open { presence.openRequests = open }
    }

    /// The chat view installs its narrow update counter here. Keeping it
    /// out of the published store means a streamed commit cannot re-render
    /// the sidebar, profile or Activity screens.
    func attachStreamPulse(_ pulse: StreamPulse) {
        streamPulse = pulse
    }

    // MARK: - Attach

    /// Where getting the history stands, and whether the remembered chat
    /// was gone from the host (so what is open is a new one).
    @Published private(set) var attachStatus: AttachStatus = .connecting
    @Published private(set) var attachFailure: String?
    private var attachPhase = "Gateway connection"
    @Published private(set) var earlierChatWasGone = false
    /// Bumped whenever the chat is detached: an attach that started before
    /// it is stale and must not touch the conversation or the connection.
    private var attachEpoch = 0
    private var attachAuthority: UUID?
    private var resumeMisses = 0
    // A detach token belongs to this exact socket and runtime session.
    private var subscription: (gateway: HermesGateway, session: String, token: String)?
    private var pendingDetach: (session: String, token: String)?

    func attach() {
        guard !attached, attachTask == nil,
              let connection, connection.state == .connected else { return }
        attachStatus = .connecting
        attachFailure = nil
        // REST authentication is already established. Do not make the chat
        // directory depend on a working WebSocket, transcript, or Activity.
        refreshSessions()
        let epoch = attachEpoch
        attachTask = Task { @MainActor [weak self] in
            await self?.attachWithRecovery()
            if self?.attachEpoch == epoch { self?.attachTask = nil }
        }
    }

    func detach() { detach(preservingIdleSocket: false) }

    private func detach(preservingIdleSocket: Bool) {
        let reusable = preservingIdleSocket && attached && gateway.isOpen && gateway.canonical
            && !sessionRunning && !isStreaming && !placeholderPending && liveTools.isEmpty
            && subscription?.gateway === gateway
        let oldSubscription = reusable ? subscription : nil
        attachEpoch += 1
        cancelRecentTranscript()
        modelCatalog = nil
        manualCompaction = nil
        currentModel = nil
        resumeMisses = 0
        attachStatus = .connecting
        attachFailure = nil
        attachTask?.cancel()
        attachTask = nil
        recovering = false
        pendingDetach = oldSubscription.map { ($0.session, $0.token) }
        subscription = nil
        if !reusable { gateway.close(notify: false) }
        attached = false
        if turnActivityID != nil && runOutcome == nil { runOutcome = "Interrupted"; detachInterrupted = true }
        if isStreaming { finishTurn() }
        finishRun()
        forgetProcesses()
        runtimeID = nil
        connectionOffer = nil
        storedKey = nil
        currentKey = nil
    }

    /// The panel's session list, straight from the host.
    /// A failed read leaves the last good list in place.
    /// Chats started on this phone that the host's list does not show yet,
    /// kept visible until it does (or for two minutes at most).
    private var provisionalRows: [String: HermesSessionRow] = [:]

    /// The host's list plus the phone's own new chats it has not caught up
    /// with. A chat the host lists is the host's own row from then on.
    static func merged(host: [HermesSessionRow], provisional: inout [String: HermesSessionRow],
                       now: Date) -> [HermesSessionRow] {
        let listed = Set(host.map(\.id))
        provisional = provisional.filter { !listed.contains($0.key) && now.timeIntervalSince($0.value.lastActive ?? now) < 120 }
        return provisional.values.sorted { ($0.lastActive ?? .distantPast) > ($1.lastActive ?? .distantPast) } + host
    }

    /// A first message makes the chat appear in the list at once, under the
    /// key the host already gave it, titled by what was said.
    func noteSent(_ text: String) {
        guard let key = storedKey, !isMainChat(key) else { return }
        let words = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let title = words.count > 40 ? String(words.prefix(40)).trimmingCharacters(in: .whitespaces) + "…" : words
        let existing = sessions.first { $0.id == key }
        let row = HermesSessionRow(id: key, title: existing?.title ?? (title.isEmpty ? "New chat" : title),
                                   source: existing?.source ?? "gui", messageCount: (existing?.messageCount ?? 0) + 1,
                                   lastActive: Date(), isActive: true, pinned: existing?.pinned ?? false,
                                   unread: false)
        if existing == nil { provisionalRows[key] = row }
        sessions.removeAll { $0.id == key }
        sessions.insert(row, at: 0)
    }

    /// The host named the chat: the row follows without a refresh.
    private func applyTitle(_ title: String, key: String) {
        if key == storedKey { presence?.noteConversationTitle(title, conversation: activityConversation) }
        guard let index = sessions.firstIndex(where: { $0.id == key }), sessions[index].title != title else { return }
        let old = sessions[index]
        let row = HermesSessionRow(id: old.id, title: title, source: old.source, messageCount: old.messageCount,
                                   lastActive: old.lastActive, isActive: old.isActive, pinned: old.pinned, unread: old.unread)
        sessions[index] = row
        if provisionalRows[key] != nil { provisionalRows[key] = row }
    }

    private func cancelSessionListRefresh() {
        sessionListRequest = UUID()
        sessionListTask?.cancel()
        sessionListTask = nil
    }

    func refreshSessions() {
        cancelSessionListRefresh()
        guard let connection, let server = connection.server else { sessionsStatus = .failed("No server is set up."); return }
        guard connection.state == .connected else {
            switch connection.state {
            case .connecting: sessionsStatus = .loading
            case .failed(let reason): sessionsStatus = .failed(reason)
            default: sessionsStatus = .failed("Not connected to the dashboard yet.")
            }
            return
        }
        if sessions.isEmpty { sessionsStatus = .loading }
        let requestedProfile = profile
        let authority = connection.authenticationGeneration
        let request = sessionListRequest
        sessionListTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.sessionListRequest == request { self.sessionListTask = nil } }
            @MainActor func current() -> Bool {
                guard !Task.isCancelled,
                      self.sessionListRequest == request,
                      self.connection === connection,
                      connection.server == server,
                      connection.authenticationGeneration == authority,
                      connection.state == .connected else { return false }
                return true
            }
            guard current() else { return }
            do {
                let (data, response) = try await connection.signedRequest(
                    path: "api/sessions",
                    query: [URLQueryItem(name: "profile", value: requestedProfile),
                            URLQueryItem(name: "order", value: "recent"),
                            URLQueryItem(name: "archived", value: "exclude"),
                            URLQueryItem(name: "limit", value: "100"),
                            URLQueryItem(name: "min_messages", value: "1"),
                            URLQueryItem(name: "exclude_sources", value: "cron,kanban,oneshot,subagent,tool")],
                    stored: server)
                guard current() else { return }
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else {
                    sessionsStatus = .failed(Self.sessionsFailure(code: code, data: data))
                    return
                }
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = object["sessions"] as? [[String: Any]] else {
                    sessionsStatus = .failed("The host's chat list was not in the expected shape.")
                    return
                }
                // The list on screen is replaced only by a real answer.
                sessions = Self.merged(host: rows.compactMap(Self.sessionRow(from:)),
                                       provisional: &provisionalRows, now: Date())
                sessionsStatus = .loaded
                // The REST list is usable even when the gateway cannot
                // attach. Main Chat discovery is optional enrichment here.
                if attached && gateway.isOpen {
                    _ = await lookupMainChat()
                    guard current() else { return }
                    if isMainChat(currentKey) { mainUnread = false }
                }
            } catch {
                guard current() else { return }
                // The last good list stays; the panel says the read failed.
                if error is HermesResponseBudget.LimitError {
                    sessionsStatus = .failed("The dashboard's chat list exceeded the response size limit.")
                } else {
                    sessionsStatus = .failed("Dashboard chat-list request failed (\((error as NSError).code)).")
                }
            }
        }
    }

    /// Plain words for a refused list request.
    static func sessionsFailure(code: Int, data: Data) -> String {
        let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
        switch code {
        case 401, 403: return "The host did not accept this sign-in (\(code))."
        case 0: return "The host sent no answer."
        default: return "The host refused the chat list (\(code))" + (detail.map { ": \($0)" } ?? ".")
        }
    }

    private static func sessionRow(from row: [String: Any]) -> HermesSessionRow? {
        guard let id = row["id"] as? String else { return nil }
        let rawTitle = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var stamp: Date?
        stamp = HermesDate.parse(row, keys: ["last_active", "updated_at", "ended_at", "started_at"])
        return HermesSessionRow(
            id: id,
            title: (rawTitle?.isEmpty == false) ? rawTitle! : "Untitled chat",
            source: row["source"] as? String ?? "",
            messageCount: row["message_count"] as? Int ?? 0,
            lastActive: stamp,
            isActive: row["is_active"] as? Bool ?? false,
            pinned: row["pinned"] as? Bool ?? false,
            unread: row["unread"] as? Bool ?? false)
    }

    /// Opens another of the host's sessions in the chat. What the phone
    /// already holds of it is on screen at once; the host's copy is read in
    /// the background and merged in.
    func switchSession(to key: String, approvalRecovery: OutgoingTarget? = nil) {
        guard key != storedKey, let address = connection?.server?.address else { return }
        approvalRecoveryTarget = approvalRecovery
        leaveCurrentConversation(park: true)
        detach(preservingIdleSocket: true)
        Self.saveChatKey(key, for: address, profile: profile)
        let id = Self.cacheID(address, profile, key)
        reclaimBackground(id)
        showCached(id)
        previewResumedRun()
        markRead(key)
        attach()
    }

    /// What the phone already knows of a run that carried on while the
    /// reader was away, on screen at once; the host's answer to the attach
    /// confirms it or takes it back.
    private func previewResumedRun() {
        guard let run = resumedRun, run.finished == nil, !run.isStale(now: Date()) else { return }
        turnActivityID = run.activityID
        turnStartedAt = run.startedAt
        liveTools = run.tools
        toolsInFlight = Dictionary(run.tools.map { ($0.id, $0.name) }, uniquingKeysWith: { _, new in new })
        adoptedToolIDs = Set(run.tools.map(\.id))
        statusBase = run.base
        delegation = run.delegation
        activityUnconfirmed = true
        // At once: nothing to wait for, this is a return, not a new line. The
        // line is rebuilt from the open call by the same function the live
        // path uses, never a stock "Thinking" while a call is known to run.
        let line = currentStatusLine(assumeActive: true)
        if let line { hold.release(line, monotonicNow: .now) }
        presence?.liveStep = line
        previewTask?.cancel()
        previewTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, self.activityUnconfirmed, !self.isStreaming else { return }
            self.dropPreview()
        }
    }

    /// The host did not confirm a restored run (no answer, or it ended).
    private func dropPreview() {
        previewTask?.cancel(); previewTask = nil
        guard activityUnconfirmed else { return }
        activityUnconfirmed = false
        turnActivityID = nil; turnStartedAt = nil
        resetNarration()
        liveTools.removeAll(); toolsInFlight.removeAll(); adoptedToolIDs.removeAll()
        statusBase = .none
        delegation = DelegationLedger()
        hold = StatusHold()
        resetPillEvidence()
        presence?.liveStep = nil
    }

    /// The stored key of the conversation on screen, or nil when the screen
    /// shows nothing or shows a different conversation than the one the
    /// app is tracking. Unread belongs to one conversation, so this decides
    /// which badge — if any — the reader has actually looked at.
    static func readKey(shownID: String?, address: String?, profile: String, storedKey: String?) -> String? {
        guard let shownID, let address, let storedKey else { return nil }
        return cacheID(address, profile, storedKey) == shownID ? storedKey : nil
    }

    /// Clears unread for the conversation on screen only. The reader has
    /// seen it; a conversation running in the background keeps its badge.
    func markShownRead() {
        guard let key = Self.readKey(shownID: shownID,
                                    address: connection?.server?.address,
                                    profile: profile,
                                    storedKey: storedKey) else { return }
        markRead(key)
    }

    /// What the app should do when it comes back to the foreground with a
    /// chat on screen. Only a live run parked for that conversation is
    /// worth taking back at once; anything else refreshes from what the app
    /// already knows rather than inventing a turn.
    enum ForegroundResume {
        @MainActor
        static func adoptsParkedRun(shownID: String?, parked: [String: BackgroundRun],
                                   alreadyStreaming: Bool, now: Date = Date()) -> Bool {
            guard !alreadyStreaming, let shownID,
                  let run = parked[shownID], run.finished == nil,
                  !run.isStale(now: now) else { return false }
            return true
        }
    }

    /// The app became visible again. A run parked for the conversation on
    /// screen is taken back immediately, so the avatar and the status line
    /// are live before any network round trip; otherwise the header
    /// refreshes from what the app already knows.
    func foregroundResume() {
        requestRecentTranscript()
        restoreOutgoing()
        scheduleOutboxDrain()
        let parked = backgroundRuns
        if ForegroundResume.adoptsParkedRun(shownID: shownID, parked: parked, alreadyStreaming: isStreaming),
           let id = shownID, let run = parked[id] {
            reclaimBackground(id)
            adopt(run)
            return
        }
        refreshStatus()
    }

    /// Opening a chat reads it: the host's mark is cleared, quietly.
    func markRead(_ key: String) {
        let wasUnread = isMainChat(key) ? mainUnread : (sessions.first { $0.id == key }?.unread ?? false)
        guard wasUnread else { return }
        if isMainChat(key) { mainUnread = false }
        if let i = sessions.firstIndex(where: { $0.id == key }) { sessions[i].unread = false }
        let scope = mutationScope
        Task { _ = await mutateSession(key, fields: ["unread": false], scope: scope) }
    }

    /// Starts a fresh chat: forgets the remembered session
    /// key, so the next attach creates a new session on the
    /// host, and clears the visible conversation. The old
    /// session stays on the host, untouched.
    func startNewSession(park: Bool = true) {
        approvalRecoveryTarget = nil
        leaveCurrentConversation(park: park)
        detach()
        if let address = connection?.server?.address {
            var map = Self.chatKeyMap()
            map[address + "|" + profile] = nil
            if let data = try? JSONEncoder().encode(map),
               let raw = String(data: data, encoding: .utf8) {
                Keychain.set(raw, forKey: Self.chatKeyItem)
            }
        }
        knownRequestMessages.removeAll()
        requestsByMessage.removeAll()
        delegation = DelegationLedger()
        lastAnchorID = nil
        shownID = nil
        presence?.shownConversation = nil
        onReplaceAll?([])
        viewRestore = ViewRestore()
        attach()
    }

    // MARK: Conversation cache

    static func cacheID(_ address: String, _ profile: String, _ key: String) -> String {
        ConversationCache.id(server: address, profile: profile, session: key)
    }

    /// Coalesce transcript and draft updates but always give the trailing
    /// edit a save opportunity. The timer never carries a stale snapshot.
    func scheduleVisiblePersistence() {
        guard localSaveTask == nil, let id = shownID,
              let server = connection?.server, shownOwner == ConversationOwner(server) else { return }
        let owner = ConversationOwner(server)
        let delay = max(0, 2 - Date().timeIntervalSince(lastLocalSave))
        localSaveTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.localSaveTask = nil
            guard !Task.isCancelled, self.shownID == id, self.shownOwner == owner,
                  self.connection?.server.map(ConversationOwner.init) == owner else { return }
            _ = self.saveVisibleConversation()
        }
    }

    @discardableResult
    func saveVisibleConversation() -> Bool {
        persistConversation(provideMessages?() ?? [])
    }

    /// Keeps what the screen shows for the conversation it belongs to.
    /// Called as the rows change and again just before leaving.
    @discardableResult
    func persistConversation(_ messages: [ChatMessage]) -> Bool {
        guard let id = shownID else { return false }
        let rows = messages.filter { !$0.isSample && $0.id != streamingMessageID }
        let owner = connection?.server.map(ConversationOwner.init)
        guard shownOwner == owner else { return false }
        if let server = connection?.server {
            guard id.hasPrefix(server.address + "|" + server.profileName + "|") else { return false }
        }
        localSaveTask?.cancel()
        localSaveTask = nil
        lastLocalSave = Date()
        // A view change can deliver transcript callbacks before the new
        // composer mounts. Preserve its own saved draft, not the old chat's.
        let draft = draftProvider?() ?? cache.load(id, owner: owner)?.draft
        guard !rows.isEmpty || !(draft ?? "").isEmpty else { return false }
        guard cache.save(CachedConversation(messages: rows, reading: readingProvider?(),
                                           draft: draft, savedAt: Date()), id: id, owner: owner) else { return false }
        cache.lastID = id
        return true
    }

    /// Puts the phone's copy of a conversation on screen, or nothing when
    /// there is none (the placeholder then says it is loading).
    private func showCached(_ id: String) {
        knownRequestMessages.removeAll()
        requestsByMessage.removeAll()
        delegation = DelegationLedger()
        lastAnchorID = nil
        shownID = id
        currentModel = knownModels[id]
        presence?.shownConversation = id
        let cached = cache.load(id, owner: connection?.server.map(ConversationOwner.init))
        onReplaceAll?(cached?.messages ?? [])
        viewRestore = ViewRestore(reading: cached?.reading, draft: cached?.draft)
        restoreOutgoing()
    }

    /// Before the screen moves on: the conversation is saved with its
    /// reading position and draft, and a turn that is still running keeps
    /// going in the background instead of being marked interrupted.
    private func leaveCurrentConversation(park: Bool) {
        if park { parkRunIfRunning() }
        persistConversation(provideMessages?() ?? [])
        // Nothing of this chat's activity follows the reader to the next.
        runEndTask?.cancel(); runEndTask = nil
        holdTask?.cancel(); holdTask = nil
        hold = StatusHold()
        resetPillEvidence()
        presence?.liveStep = nil
    }

    /// Backoff 1, 2, 4, 8, 16, 30 — the host's own rhythm —
    /// while the connection itself stays up.
    /// The history carried by the latest resume reply.
    private var resumeMessages: [[String: Any]]?

    private func attachWithRecovery() async {
        let epoch = attachEpoch
        let authority = connection?.authenticationGeneration
        attachAuthority = authority
        var delay: TimeInterval = 1
        while !Task.isCancelled, epoch == attachEpoch, connection?.authenticationGeneration == authority {
            do {
                attachPhase = "Gateway connection"
                try await performAttach(epoch: epoch)
                try checkCurrent(epoch)
                guard gateway.isOpen, runtimeID?.isEmpty == false else {
                    throw HermesRPCError(code: -1, message: "The gateway closed before attachment completed.")
                }
                attached = true
                attachStatus = .ready
                attachFailure = nil
                currentKey = storedKey
                // The normal resume has supplied and reconciled the live
                // cards. The parked hints are no longer needed for this chat.
                if let shownID { forgetParkedApprovals(shownID) }
                approvalRecoveryTarget = nil
                restoreOutgoing()
                requestRecentTranscript()
                refreshSessions()
                scheduleOutboxDrain()
                return
            } catch {
                // A newer attach (or a detach) owns the connection now.
                guard epoch == attachEpoch, connection?.authenticationGeneration == authority, !Task.isCancelled else { return }
                gateway.close(notify: false)
                attached = false
                attachStatus = .failed
                let code = (error as? HermesRPCError)?.code ?? (error as NSError).code
                attachFailure = "\(attachPhase) failed (\(code))."
                if error is ApprovalRecoveryUnavailable {
                    sessionNotice = "The original approval conversation could not be verified. No approval was sent."
                    return
                }
                guard let connection, connection.state == .connected else { return }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 30)
            }
        }
    }

    private func checkCurrent(_ epoch: Int) throws {
        if epoch != attachEpoch || Task.isCancelled
            || (attachAuthority != nil && attachAuthority != connection?.authenticationGeneration) {
            throw CancellationError()
        }
    }

    private func performAttach(epoch: Int) async throws {
        guard let connection, let server = connection.server else {
            throw HermesRPCError(code: -1, message: "No server.")
        }
        let recovery = approvalRecoveryTarget
        if let recovery, !recovery.matchesOriginalProfile(server) { throw ApprovalRecoveryUnavailable() }
        beginReplayCollection()
        // An unconfirmed detach leaves server ownership ambiguous: discard that socket.
        if let old = pendingDetach, gateway.isOpen {
            do {
                let receipt = try await gateway.call("session.detach", [
                    "session_id": old.session, "subscription_id": old.token,
                ])
                try checkCurrent(epoch)
                guard receipt["session_id"] as? String == old.session,
                      receipt["subscription_id"] as? String == old.token,
                      receipt["detached"] as? Bool == true else {
                    throw HermesRPCError(code: -1, message: "The detach was not confirmed.")
                }
            } catch {
                try checkCurrent(epoch)
                gateway.close(notify: false)
                presence?.chatAttached = false
            }
            pendingDetach = nil
        }
        if !gateway.isOpen {
            pendingDetach = nil
            try await gateway.connect(connection: connection, base: server.baseURL)
        }
        try checkCurrent(epoch)
        resumeMessages = nil

        // Identify: the app's own gui session. Its key is
        // remembered across launches; a key the host has
        // forgotten (4001) falls through to a fresh session.
        var resumed = false
        var activitySnapshot: [String: Any]?
        // Main Chat is the host's canonical Bot Chat for this profile, found
        // by its exact title, never by newest or oldest. The first launch
        // with this lookup opens it (the earlier app chat stays in the list).
        attachPhase = "Conversation lookup"
        let known = await lookupMainChat()
        try checkCurrent(epoch)
        if recovery == nil, case .some(let found) = known, !Self.mainAdopted(server.address, profile) {
            if let found { Self.saveChatKey(found, for: server.address, profile: profile) }
            else { Self.clearChatKey(for: server.address, profile: profile); createAsMain = true }
            Self.markMainAdopted(server.address, profile)
        }
        attachPhase = "Conversation restore"
        if let key = recovery?.sessionKey ?? Self.savedChatKey(for: server.address, profile: profile) {
            storedKey = key
            do {
                let reply = try await gateway.call("session.resume", [
                    "profile": profile, "session_id": key,
                    "source": "gui", "omit_messages": false,
                ])
                try checkCurrent(epoch)
                resumeMisses = 0
                if gateway.canonical, let session = reply["session_id"] as? String, !session.isEmpty,
                   let token = reply["subscription_id"] as? String, !token.isEmpty {
                    subscription = (gateway, session, token)
                } else {
                    subscription = nil
                }
                if let info = reply["info"] as? [String: Any], let model = info["model"] as? String, !model.isEmpty { currentModel = model }
                runtimeID = reply["session_id"] as? String
                let returnedKey = (reply["stored_session_id"] as? String) ?? (reply["session_key"] as? String)
                if let recovery, returnedKey != recovery.sessionKey || runtimeID?.isEmpty != false {
                    throw ApprovalRecoveryUnavailable()
                }
                self.storedKey = returnedKey ?? key
                generation = reply["execution_generation"] as? Int
                // The host states a running turn at the top of the reply (its
                // `running` and `status`); `info` is the status bar's data and
                // does not carry it. Reading only `info` made a run started on
                // another client look idle until the next event arrived.
                sessionRunning = Self.hostSaysRunning(reply)
                #if DEBUG
                let traceSnapshot: [String: Any] = ["type": "session.resume.snapshot", "payload": reply]
                CompactionTrace.record("snapshot", traceSnapshot, context: compactionTraceContext(traceSnapshot))
                #endif
                if sessionRunning { attachedRunning = true; refreshStatus() }
                // Request cards are adopted only after the visible cache is
                // scoped to the session returned by this resume.
                resumeMessages = reply["messages"] as? [[String: Any]]
                activitySnapshot = reply
                resumed = true
            } catch let error as HermesRPCError where ResumeRefusal.verdict(code: error.code, misses: resumeMisses) != .notARefusal {
                try checkCurrent(epoch)
                resumeMisses += 1
                if ResumeRefusal.verdict(code: error.code, misses: resumeMisses - 1) == .retry { throw error }
                // Refused for the whole window: the host does not have it.
                resumeMisses = 0
                storedKey = nil
                earlierChatWasGone = true
            }
        }
        if !resumed {
            // Recovering an approval must not create a replacement chat or
            // make the old request appear answerable in a different session.
            if recovery != nil { throw ApprovalRecoveryUnavailable() }
            var params: [String: Any] = ["source": "gui"]
            if createAsMain {
                params["profile"] = profile
                params["title"] = Self.mainChatTitle
                params["hidden"] = true
                params["follow_profile_config"] = true
            }
            let created = try await gateway.call("session.create", params)
            try checkCurrent(epoch)
            runtimeID = created["session_id"] as? String
            if let info = created["info"] as? [String: Any], let model = info["model"] as? String, !model.isEmpty { currentModel = model }
            storedKey = (created["stored_session_id"] as? String) ?? (created["session_key"] as? String)
            if let storedKey { Self.saveChatKey(storedKey, for: server.address, profile: profile) }
            if createAsMain { mainKey = storedKey; mainRoot = storedKey; createAsMain = false }
        }

        // The settled history comes from the resume
        // snapshot itself — the same reply that attached
        // us. (It used to come from a REST call that ran
        // alongside the socket; on his real host that call
        // is the one link that kept failing, and every
        // failure emptied the chat.)
        // What is on screen must belong to this session: otherwise the
        // phone's copy of it replaces what was there (a different chat's
        // rows must never be merged into this one).
        if let storedKey {
            let id = Self.cacheID(server.address, profile, storedKey)
            if let currentModel { knownModels[id] = currentModel }
            presence?.shownConversation = id
            if id != shownID || shownOwner != ConversationOwner(server) {
                let cached = cache.load(id, owner: ConversationOwner(server))
                // An unscoped or previous-session local transcript must never
                // become a new session's history by assumption.
                shownID = id
                onReplaceAll?(cached?.messages ?? [])
                viewRestore = ViewRestore(reading: cached?.reading, draft: cached?.draft)
            }
            cache.lastID = id
            if let activitySnapshot, runtimeID != nil {
                adoptOpenRequests(from: activitySnapshot)
            }
        }
        if storedKey != nil {
            let transcript = Self.transcript(from: resumeMessages ?? [])
            // Requests live only in this list — the host's
            // transcript has no trace of them — so a reload
            // (leaving the chat, a reconnect) must carry
            // this session's request cards over, or an
            // unanswered question silently disappears.
            let current = provideMessages?() ?? []
            let carried = current.filter { $0.request != nil }
            if !resumed {
                // A new session has nothing of the old one: the phone's
                // copy of a chat the host no longer has must not pose as it.
                onReplaceAll?(carried)
            } else {
                // An empty transcript never blanks a real chat: if the
                // reload came back with nothing while the phone already
                // holds the conversation, the phone's copy stays.
                let currentIsReal = current.contains { $0.serverID != nil || $0.request != nil }
                if !transcript.isEmpty || !currentIsReal {
                    // Rows the screen already holds keep their identity and
                    // their phone-only parts; only what is new is added, and
                    // a reload that changes nothing touches nothing.
                    let merged = ConversationMerge.merge(current: current, incoming: transcript, streamingID: streamingMessageID)
                    if !ConversationMerge.isUnchanged(merged, current) { onReplaceAll?(merged) }
                    let present = Set((provideMessages?() ?? []).filter { !$0.isUser }.map(\.id))
                    delegation.reanchor(keeping: present, to: (provideMessages?() ?? []).last(where: { !$0.isUser && $0.request == nil })?.id)
                    lastAnchorID = delegation.isEmpty ? nil : lastAnchorID.flatMap { present.contains($0) ? $0 : nil }
                }
            }
            // A card still asking that the host's own snapshot
            // does not list is a question nobody is waiting on
            // any more (answered on another surface, timed out,
            // cancelled, or lost with a host restart). The host
            // lists every unanswered request of the session in
            // the resume reply (the key is left out when there
            // are none), and that reply has already been read
            // above, so this decides from the host's state, not
            // from elapsed time.
            reconcileCarriedRequests(carried.map(\.id))
        }
        // Render the verified transcript before doing secondary Activity
        // reads. Those reads must not keep an otherwise valid history blank.
        if let activitySnapshot, let runtimeID, let id = shownID {
            attachPhase = "Activity restoration"
            try await restoreActivity(snapshot: activitySnapshot, conversation: id, session: runtimeID, attach: epoch)
        }
        // The host's word on whether the run is still going decides: a run
        // that carried on while the reader was away is picked up where it is,
        // one that finished is closed, and nothing stays "working" on trust.
        let returning = resumedRun
        resumedRun = nil
        previewTask?.cancel(); previewTask = nil
        if !sessionRunning { dropPreview() }
        activityUnconfirmed = false
        attachedRunning = false
        if sessionRunning {
            if let returning, returning.storedKey == storedKey, returning.finished == nil { adopt(returning) } else {
                beginTurn(prompt: "")
                // Calls the host has begun and not answered: from the event
                // replay when it carried them, else from the transcript's tail.
                let open = replayOpenTools.isEmpty ? Self.unansweredTools(in: resumeMessages ?? []) : replayOpenTools
                for tool in open where !liveTools.contains(where: { $0.id == tool.id }) {
                    liveTools.append(tool); adoptedToolIDs.insert(tool.id); toolsInFlight[tool.id] = tool.name
                }
                replayOpenTools = []
                refreshStatus()
            }
        } else if let returning {
            closeActivity(returning.activityID)
        }
    }

    /// Only the Activity projection consumes this bounded replay; transcript
    /// history, server requests and the streaming ledger keep their existing paths.
    func restoreActivity(snapshot: [String: Any], conversation: String, session: String, attach epoch: Int) async throws {
        guard let presence else { return }
        replayOpenTools = []
        let history = snapshot["messages"] as? [[String: Any]] ?? []
        presence.reconcileActivityHistory(history, conversation: conversation)
        guard gateway.canonical, let authority = snapshot["authority_epoch"] as? Int,
              let generation = snapshot["execution_generation"] as? Int else {
            await refreshDelegation()
            try checkCurrent(epoch)
            await refreshProcesses()
            try checkCurrent(epoch)
            narrateOpenWork(in: conversation)
            return
        }
        let replayEpoch = snapshot["replay_epoch"] as? String
        let sequence = snapshot["last_sequence"] as? Int
        let running = Self.hostSaysRunning(snapshot)
        if running {
            turnActivityID = presence.activityAtSnapshot(conversation: conversation, authority: authority, generation: generation,
                                                         running: true, epoch: replayEpoch, sequence: sequence)
            // A current run may already have published calls before this attachment.
            if let id = turnActivityID, let replayEpoch {
                presence.updateWork(id) { work in
                    if work.replayEpoch == nil || work.startSequence == sequence {
                        work.replayEpoch = replayEpoch
                        work.replayFrom = 0
                    }
                }
            }
        }
        if let replayEpoch, let sequence {
            var cursors = presence.activityReplayCursors(conversation: conversation, epoch: replayEpoch, through: sequence)
            if let target = outgoingTarget, target.conversation == conversation,
               let entries = try? cache.outgoingIndex(),
               entries.contains(where: { $0.target == target && $0.delivery == .unconfirmed }),
               !cursors.contains(0) { cursors.insert(0, at: 0) }
            for cursor in cursors {
                let replay = try? await gateway.call("session.events.since", ["session_id": session, "profile": profile,
                                                                           "replay_epoch": replayEpoch, "last_sequence": cursor], timeout: 3)
                try checkCurrent(epoch)
                // A refetch verdict (truncated, epoch moved, cursor ahead) is
                // never trusted as a replay; the next cursor is tried and the
                // stored history below and the transcript read recover receipts.
                guard ReplayWindow.classify(replay, expectedEpoch: replayEpoch, cursor: cursor).isContiguous,
                      let replay, let events = replay["events"] as? [[String: Any]] else {
                    if replay == nil { break }
                    continue
                }
                for event in events { reconcileOutgoingReceipt(event, session: session, conversation: conversation) }
                presence.reconcileActivityReplay(events, conversation: conversation, session: session)
                // The calls this replay opened and did not close are what the
                // run is doing now: the pill says so on arrival instead of
                // "Thinking" until the next tool event.
                if running { replayOpenTools = Self.openTools(in: events) }
                break
            }
        }
        try checkCurrent(epoch)
        reconcileOutgoingFromHistory(history, conversation: conversation)
        if !running {
            _ = presence.activityAtSnapshot(conversation: conversation, authority: authority, generation: generation,
                                            running: false, epoch: replayEpoch, sequence: sequence)
        }
        await refreshDelegation()
        try checkCurrent(epoch)
        await refreshProcesses()
        try checkCurrent(epoch)
        narrateOpenWork(in: conversation)
    }

    // MARK: Runs that outlive the screen

    /// A turn still running is kept alive on its own connection while the
    /// screen moves to another chat; the host parks a detached session and
    /// only gives up on one that has gone silent for ten minutes.
    func parkRunIfRunning() {
        guard attached, let id = shownID, let key = storedKey, runOutcome == nil else { return }
        let hasTurn = sessionRunning || isStreaming || !liveTools.isEmpty
        let hasDependents = presence?.hasLiveActivityDependents(in: id) == true || delegation.tasks.contains { $0.state.isLive }
        let heldApprovals = (presence?.openRequests ?? []).filter {
            $0.request.kind == .approval && currentRequest($0.messageID) == $0.request
                && requestsByMessage[$0.messageID] == $0.request
        }
        guard hasTurn || hasDependents || !heldApprovals.isEmpty else { return }
        // The unfinished reply is not kept: the host's own copy arrives when
        // the reader returns, and a half row would only be a duplicate then.
        if let streamingMessageID { onRemove?(streamingMessageID) }
        var run = BackgroundRun(cacheID: id, storedKey: key, runtimeID: runtimeID, activityID: turnActivityID,
                                startedAt: turnStartedAt, tools: liveTools, base: statusBase,
                                delegation: delegation, now: Date())
        run.waiting = (presence?.openRequests.isEmpty ?? true) ? 0 : 1
        // The socket may only be observing a child or process. Don't adopt it
        // later as an unfinished answer or show it as another active turn.
        if !hasTurn && heldApprovals.isEmpty { run.finished = .completed }
        dropBackground(id)
        while backgroundRuns.count >= Self.maxBackgroundRuns, let oldest = backgroundRuns.min(by: { $0.value.lastEvent < $1.value.lastEvent })?.key {
            dropBackground(oldest, close: true)
        }
        let parked = gateway
        gateway = makeGateway()
        wire(gateway)
        let parkedTarget = connection?.server.map { OutgoingTarget(server: $0, session: key) }
        let parkedAuthority = connection?.authenticationGeneration
        let parkedRuntime = run.runtimeID
        parked.onEvent = { [weak self, weak parked] event in
            guard let self, let parked, self.backgroundGateways[id] === parked,
                  self.connection?.authenticationGeneration == parkedAuthority else { return }
            if parked.canonical, let target = parkedTarget, let session = parkedRuntime,
               target.conversation == id {
                self.reconcilePersistedOutgoing(event, session: session, target: target)
            }
            if let target = parkedTarget, let session = parkedRuntime {
                var next = self.parkedApprovalBook
                next.receiveEvent(event, target: target, runtime: session, authority: parkedAuthority, canonical: parked.canonical)
                if next != self.parkedApprovalBook { self.parkedApprovalBook = next }
            }
            self.backgroundEvent(id, event)
        }
        parked.onServerRequest = { [weak self, weak parked] frame in
            guard let self, let parked, self.backgroundGateways[id] === parked,
                  self.connection?.authenticationGeneration == parkedAuthority else { return }
            if let target = parkedTarget, let session = parkedRuntime {
                var next = self.parkedApprovalBook
                next.receiveRequest(frame, target: target, runtime: session, authority: parkedAuthority, canonical: parked.canonical)
                if next != self.parkedApprovalBook { self.parkedApprovalBook = next }
            }
            self.backgroundRequest(id)
        }
        parked.onClose = { [weak self, weak parked] _ in
            guard let self, let parked, self.backgroundGateways[id] === parked else { return }
            self.backgroundClosed(id)
        }
        backgroundGateways[id] = parked
        backgroundRuns[id] = run
        if let target = parkedTarget, let session = parkedRuntime {
            var next = parkedApprovalBook
            for open in heldApprovals {
                next.observe(target: target, runtime: session, authority: parkedAuthority,
                    envelope: open.request.envelopeID, prompt: open.request.requestID,
                    generation: open.request.generation, summary: open.text,
                    permissionTarget: open.request.permissionTarget,
                    confirmed: !parked.canonical || open.request.generation != nil)
            }
            if next != parkedApprovalBook { parkedApprovalBook = next }
        }
        releaseRunWithoutEnding()
        startBackgroundSweep()
        refreshStatus()
    }

    /// The current run's bookkeeping goes to the background; its activity
    /// entry stays open, to be closed by whatever ends the run.
    private func releaseRunWithoutEnding() {
        commitTask?.cancel(); commitTask = nil
        streamingMessageID = nil
        isStreaming = false
        placeholderPending = false
        streamingText = ""; committedText = ""
        ledger = TurnLedger()
        turnActivityID = nil; turnStartedAt = nil; runOutcome = nil; turnPrompt = ""
        resetNarration()
        toolsInFlight.removeAll(); liveTools.removeAll(); statusBase = .none; stopping = false
        sessionRunning = false
        delegation = DelegationLedger()
        lastAnchorID = nil
        adoptedToolIDs.removeAll()
    }

    private func backgroundEvent(_ id: String, _ event: [String: Any]) {
        guard var run = backgroundRuns[id] else { return }
        let canonical = backgroundGateways[id]?.canonical == true
        let prior = run.activityID
        let record = presence?.applyActivity(event, conversation: id, session: run.runtimeID,
                                             canonical: canonical, preferred: prior)
        let type = event["type"] as? String
        let merged = prior.map { presence?.activity($0) == nil } == true
        if let record {
            let previous = prior.flatMap { presence?.activity($0)?.work?.execution }
            let incoming = presence?.activity(record)?.work?.execution
            if let previous, let incoming, previous.authority == incoming.authority,
               incoming.generation < previous.generation { return }
            if prior == nil || merged || type == "message.start" || type == "tool.start" { run.activityID = record }
        }
        if let record { narrateWorkIfNeeded(record) }
        if type == "reasoning.delta", let target = record ?? prior,
           (event["session_id"] as? String).map({ $0 == run.runtimeID }) ?? !canonical,
           let text = (event["payload"] as? [String: Any])?["text"] as? String {
            presence?.noteReasoning(text, record: target)
        }
        if type == "tool.complete", let record,
           let callID = ActivityWork.callID(event["payload"] as? [String: Any] ?? [:]) {
            narrateCompletedCallIfNeeded(record, callID: callID)
        }
        if canonical && (type == "session.info" || type == "message.complete" || type == "error"),
           record == nil || (prior != nil && !merged && prior != record) { return }
        let payload = event["payload"] as? [String: Any] ?? [:]
        if canonical, type == "session.info", payload["running"] as? Bool == false,
           let record, presence?.activity(record)?.work?.phase.open == true { return }
        if type == "tool.start", let record, let id = ActivityWork.callID(payload),
           presence?.activity(record)?.work?.calls.first(where: { $0.id == id })?.result != nil { return }
        run.apply(event, now: Date())
        if run.finished != nil && presence?.hasLiveActivityDependents(in: id) != true {
            endBackground(id, run)
        } else {
            backgroundRuns[id] = run
        }
        if type == "tool.complete", let gateway = backgroundGateways[id] {
            Task { @MainActor [weak self] in await self?.refreshParkedProcesses(id, gateway: gateway) }
        }
        refreshStatus()
    }

    private func refreshParkedProcesses(_ id: String, gateway: HermesGateway) async {
        guard let run = backgroundRuns[id], let session = run.runtimeID,
              presence?.hasLiveActivityDependents(in: id) == true,
              let reply = try? await gateway.call("process.list", ["session_id": session], timeout: 3),
              backgroundGateways[id] === gateway else { return }
        guard let rows = reply["processes"] as? [[String: Any]] else { return }
        presence?.reconcileActivityProcesses(rows, conversation: id)
        if let latest = backgroundRuns[id], latest.finished != nil, presence?.hasLiveActivityDependents(in: id) != true {
            endBackground(id, latest)
            refreshStatus()
        }
    }

    private func backgroundRequest(_ id: String) {
        guard var run = backgroundRuns[id] else { return }
        run.requestArrived(now: Date())
        backgroundRuns[id] = run
        refreshStatus()
    }

    /// The connection of a background run closed on its own: nothing more
    /// is known about it, so it stops claiming to be working.
    private func backgroundClosed(_ id: String) {
        loseParkedApprovals(id)
        guard let run = backgroundRuns[id] else { return }
        backgroundGateways[id]?.onClose = nil
        backgroundGateways[id] = nil
        backgroundRuns[id] = nil
        closeActivity(run.activityID)
        refreshStatus()
    }

    private func endBackground(_ id: String, _ run: BackgroundRun) {
        // A terminal run is not a decision receipt for each approval.
        loseParkedApprovals(id)
        backgroundRuns[id] = nil
        if let gateway = backgroundGateways.removeValue(forKey: id) { gateway.onClose = nil; gateway.close(notify: false) }
        closeActivity(run.activityID)
    }

    /// Forgets a background run (the chat was deleted, or the reader is back).
    private func dropBackground(_ id: String, close: Bool = true) {
        loseParkedApprovals(id)
        guard let run = backgroundRuns.removeValue(forKey: id) else { return }
        publishRunningElsewhere()
        if let gateway = backgroundGateways.removeValue(forKey: id) {
            gateway.onClose = nil
            if close { gateway.close(notify: false) }
        }
        if !close { return }
        closeActivity(run.activityID)
    }

    /// The reader is going back to a conversation that kept running: its
    /// own connection is closed first (the host allows one owner), and what
    /// it knew is held for the attach to pick up.
    private func reclaimBackground(_ id: String) {
        loseParkedApprovals(id)
        guard let run = backgroundRuns.removeValue(forKey: id) else { return }
        publishRunningElsewhere()
        if let gateway = backgroundGateways.removeValue(forKey: id) { gateway.onClose = nil; gateway.close(notify: false) }
        resumedRun = run
    }

    private func closeActivity(_ id: UUID?) {
        guard let id else { return }
        presence?.updateWork(id) { $0.reduce(.disconnected) }
    }

    /// The reader is back and the host says the run is still going: the
    /// tools, thinking and children it had are shown again at once.
    private func adopt(_ run: BackgroundRun) {
        let message = ChatMessage(isUser: false, text: "")
        streamingMessageID = message.id
        lastAnchorID = message.id
        streamingText = ""; committedText = ""
        ledger = TurnLedger()
        presentationToolStarts = Set(run.tools.map(\.id))
        if let work = run.activityID.flatMap({ presence?.activity($0)?.work }) {
            presentationToolStarts.formUnion(work.calls.map(\.id))
        }
        sawToolEvent = !run.tools.isEmpty
        onAppend?(message)
        isStreaming = true
        turnActivityID = run.activityID
        turnStartedAt = run.startedAt
        if run.activityID == nil || presence?.activity(run.activityID!) == nil { openTurnEntry(prompt: turnPrompt) }
        liveTools = run.tools
        toolsInFlight = Dictionary(run.tools.map { ($0.id, $0.name) }, uniquingKeysWith: { _, new in new })
        adoptedToolIDs = Set(run.tools.map(\.id))
        statusBase = run.base
        if delegation.isEmpty { delegation = run.delegation }
        refreshStatus()
    }

    /// Tools restored from before a gap are dropped once the host says
    /// anything newer: their completion may have fallen in the gap.
    private func dropAdoptedTools() {
        guard !adoptedToolIDs.isEmpty else { return }
        liveTools.removeAll { adoptedToolIDs.contains($0.id) }
        for id in adoptedToolIDs { toolsInFlight.removeValue(forKey: id) }
        adoptedToolIDs.removeAll()
    }

    /// Sign-out or removing the server: nothing keeps running for it.
    func dropAllBackground() {
        for id in Array(backgroundRuns.keys) { dropBackground(id) }
        backgroundSweep?.cancel(); backgroundSweep = nil
        refreshStatus()
    }

    private func startBackgroundSweep() {
        guard backgroundSweep == nil else { return }
        backgroundSweep = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let now = Date()
                for (id, run) in self.backgroundRuns where run.isStale(now: now) {
                    // Silent for minutes: not claimed as working any more.
                    self.loseParkedApprovals(id)
                    self.backgroundGateways[id]?.onClose = nil
                    self.backgroundGateways.removeValue(forKey: id)?.close(notify: false)
                    self.backgroundRuns[id] = nil
                    self.closeActivity(run.activityID)
                }
                for (id, gateway) in self.backgroundGateways {
                    await self.refreshParkedProcesses(id, gateway: gateway)
                }
                self.refreshStatus()
                if self.backgroundRuns.isEmpty { self.backgroundSweep = nil; return }
            }
        }
    }

    private func publishRunningElsewhere() {
        let keys = Set(backgroundRuns.values.compactMap { $0.finished == nil ? $0.storedKey : nil })
        if keys != runningElsewhere { runningElsewhere = keys }
    }

    /// An attach starts listening for the requests the host hands
    /// back, so the cards it does not hand back can be told apart.
    func beginReplayCollection() {
        replayedEnvelopes.removeAll()
        collectingReplays = true
    }

    // MARK: - Background processes

    /// A process the host's registry lists as running for this session.
    /// Only the command's *kind* ever reaches the screen, never the command.
    struct HostProcess: Equatable { let id: String; let command: String? }
    private var backgroundProcesses: [HostProcess] = []
    private var processFailures = 0
    private var processPoll: Task<Void, Never>?

    /// Only entries the host says are still running count; an exited entry
    /// lingers in its registry for a while and is not work.
    static func runningProcesses(from reply: [String: Any]) -> [HostProcess] {
        (reply["processes"] as? [[String: Any]] ?? []).compactMap { entry in
            guard (entry["status"] as? String ?? "running").lowercased() == "running",
                  let id = entry["session_id"] as? String, !id.isEmpty else { return nil }
            return HostProcess(id: id, command: entry["command"] as? String)
        }
    }

    /// What is true of the work, not of the model: "Background: …" says the
    /// foreground turn is not what is running.
    static func backgroundLine(_ processes: [HostProcess]) -> String? {
        guard !processes.isEmpty else { return nil }
        if processes.count > 1 { return "\(processes.count) background tasks running" }
        let phrase = LiveStatus.shellPhrase(processes[0].command)
        return phrase == "Running a command" ? "Running a background task" : LiveStatus.shorten("Background: \(phrase)")
    }

    /// The host's own snapshot of this session's processes. Silence settles
    /// nothing: a failed call keeps what was confirmed for a while, then
    /// drops to unknown (not shown) after three misses.
    func refreshProcesses() async {
        guard let runtimeID else { return }
        let epoch = attachEpoch, key = currentKey
        do {
            let reply = try await gateway.call("process.list", ["session_id": runtimeID])
            guard epoch == attachEpoch, key == currentKey else { return }
            processFailures = 0
            if let conversation = shownID, let rows = reply["processes"] as? [[String: Any]] {
                presence?.reconcileActivityProcesses(rows, conversation: conversation)
            }
            let running = Self.runningProcesses(from: reply)
            if running != backgroundProcesses { backgroundProcesses = running; refreshStatus() }
        } catch {
            guard epoch == attachEpoch, key == currentKey else { return }
            processFailures += 1
            if processFailures >= 3, !backgroundProcesses.isEmpty { backgroundProcesses = []; refreshStatus() }
        }
        keepPolling()
    }

    /// While something is confirmed running, ask again; the loop ends by
    /// itself the moment the host lists nothing.
    private func keepPolling() {
        guard !backgroundProcesses.isEmpty, processPoll == nil else { return }
        processPoll = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.processPollInterval))
            guard let self, !Task.isCancelled else { return }
            self.processPoll = nil
            await self.refreshProcesses()
        }
    }
    static let processPollInterval: Double = 8

    private func forgetProcesses() {
        processPoll?.cancel(); processPoll = nil
        processFailures = 0
        if !backgroundProcesses.isEmpty { backgroundProcesses = [] }
    }

    /// What the host says is running for this session right now. It is
    /// the only history of children the host keeps for a phone that was
    /// away; anything it does not list is shown as unknown, never done.
    func refreshDelegation() async {
        guard let runtimeID else { return }
        let epoch = attachEpoch
        guard let reply = try? await gateway.call("subagent.list", ["session_id": runtimeID]),
              epoch == attachEpoch, self.runtimeID == runtimeID else { return }
        let roster = reply["subagents"] as? [[String: Any]] ?? []
        if let conversation = shownID {
            presence?.reconcileActivityChildren(roster, conversation: conversation)
        }
        let anchor = lastAnchorID ?? provideMessages?().last(where: { !$0.isUser })?.id
        delegation.reconcile(roster: roster, anchor: anchor)
    }

    /// Requests the host still holds open arrive with the resume
    /// snapshot; each is delivered as if it had just arrived, and
    /// lands on its existing card when the phone already has one.
    func adoptOpenRequests(from reply: [String: Any]) {
        if let open = reply["pending_connection"] as? [String: Any] { adoptConnectionOffer(open) }
        if let open = reply["open_requests"] as? [[String: Any]] {
            open.forEach { handleServerRequest(Self.normalizedRequest($0)) }
        }
        // Questions and approvals the host holds for viewers ride in `prompts`.
        let session = reply["session_id"] as? String ?? runtimeID ?? ""
        for prompt in reply["prompts"] as? [[String: Any]] ?? [] {
            if let frame = Self.promptEnvelope(prompt, sessionID: session) { adoptPrompt(frame) }
        }
    }

    /// A viewer prompt as the request frame the cards are built from
    /// (the host's `CanonicalPendingPrompt`: kind, prompt_id, generation).
    static func promptEnvelope(_ prompt: [String: Any], sessionID: String) -> [String: Any]? {
        guard let id = prompt["prompt_id"] as? String, !id.isEmpty,
              let kind = prompt["kind"] as? String, kind == "approval" || kind == "clarify",
              prompt["execution_generation"] is Int else { return nil }
        var params = prompt
        params["kind"] = nil; params["prompt_id"] = nil
        params["session_id"] = sessionID
        if kind == "approval" { params["request_id"] = id }
        return ["id": id, "method": kind, "params": params]
    }

    /// One card per ask: a prompt the phone already shows, from a server
    /// request or an earlier replay, is not added again.
    private func adoptPrompt(_ frame: [String: Any]) {
        guard let id = frame["id"] as? String else { return }
        let shown = (provideMessages?() ?? []).contains { $0.request?.requestID == id || $0.request?.envelopeID == id }
        if shown, knownRequestMessages[id] == nil,
           (provideMessages?() ?? []).first(where: { $0.request?.requestID == id })?.request?.resolved != nil { return }
        if requestsByMessage.values.contains(where: { $0.requestID == id && $0.envelopeID != id }) { return }
        handleServerRequest(frame)
    }

    /// Settles every carried card the host did not hand back on
    /// this attach. The wording stays neutral ("No longer needed"):
    /// the host does not say whether it was answered elsewhere,
    /// timed out or was cancelled, so nothing is shown as allowed
    /// or denied.
    func reconcileCarriedRequests(_ carriedIDs: [UUID]) {
        collectingReplays = false
        let messages = provideMessages?() ?? []
        for message in messages where carriedIDs.contains(message.id) {
            guard let request = message.request, request.resolved == nil,
                  !replayedEnvelopes.contains(request.envelopeID) else { continue }
            resolve(messageID: message.id, as: "Expired")
        }
    }

    /// An open request from a resume snapshot, reshaped into
    /// the frame form a live request arrives in. Hosts send
    /// either shape; both are read.
    private static func normalizedRequest(_ raw: [String: Any]) -> [String: Any] {
        if raw["method"] is String, raw["params"] is [String: Any] { return raw }
        let method = (raw["method"] as? String) ?? (raw["kind"] as? String) ?? (raw["type"] as? String) ?? ""
        let id = (raw["id"] as? String) ?? (raw["envelope_id"] as? String) ?? (raw["request_id"] as? String) ?? ""
        var params = (raw["params"] as? [String: Any]) ?? (raw["payload"] as? [String: Any]) ?? raw
        if params["request_id"] == nil, let requestID = raw["request_id"] { params["request_id"] = requestID }
        return ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
    }

    // MARK: - The app session's remembered key

    /// The chat session belongs to one server; its key sits in
    /// the Keychain tagged with the server's address, so a
    /// different server never tries to reuse it.
    private static let chatKeyItem = "hermes.chatSession"

    /// The remembered chat key per server + profile,
    /// kept as one small JSON map so switching profiles
    /// and back finds each profile's chat again.
    private static func chatKeyMap() -> [String: String] {
        guard let raw = Keychain.string(forKey: chatKeyItem),
              let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }

    /// No name-keyed data may be stranded or reused by a different identity.
    /// This first lifecycle increment blocks, rather than migrates, local data.
    func profileLifecycleBlocker(server: StoredHermesServer, profile: String) -> String? {
        let prefix = server.address + "|" + profile + "|"
        guard connection?.server == server, server.profileName != profile,
              let presence else { return "The current chat or local history is not available for a safety check." }
        if let reason = IdeaDisk.shared.profileLifecycleBlocker(server: server, profile: profile) { return reason }
        if let reason = GoalDisk.shared.profileLifecycleBlocker(server: server, profile: profile) { return reason }
        if shownID?.hasPrefix(prefix) == true ||
            backgroundRuns.keys.contains(where: { $0.hasPrefix(prefix) }) ||
            backgroundGateways.keys.contains(where: { $0.hasPrefix(prefix) }) ||
            approvalRecoveryTarget?.profile == profile ||
            composerDrafts.hasDraft(profile: profile) {
            return "This profile has local conversation or attachment state."
        }
        do {
            if try cache.hasProfileData(server: server.address, profile: profile) {
                return "This profile has cached conversations, drafts or recovery messages on this iPhone."
            }
            if let raw = try Keychain.checkedString(forKey: Self.chatKeyItem) {
                let map = try JSONDecoder().decode([String: String].self, from: Data(raw.utf8))
                if map[server.address + "|" + profile] != nil {
                    return "This iPhone remembers a conversation for this profile."
                }
            }
            if UserDefaults.standard.object(forKey: Self.mainAdoptedKey(server.address, profile)) != nil {
                return "This iPhone remembers Main Chat state for this profile."
            }
            if try presence.hasProfileHistory(server: server.address, profile: profile) {
                return "This profile has local Activity or approval history."
            }
        } catch {
            return "Local conversation or recovery storage could not be inspected safely."
        }
        return nil
    }

    static func forgetRememberedSessions(server: String) {
        let map = chatKeyMap().filter { !$0.key.hasPrefix(server + "|") }
        if let data = try? JSONEncoder().encode(map), let raw = String(data: data, encoding: .utf8) {
            Keychain.set(map.isEmpty ? nil : raw, forKey: chatKeyItem)
        }
        let prefix = "hermes.mainChatAdopted." + server + "|"
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// The profile's canonical Main Chat. `.none` when the host could not
    /// say (nothing changes then); `.some(nil)` when it has none yet.
    private func lookupMainChat() async -> String?? {
        let owner = gateway, server = connection?.server, epoch = attachEpoch
        let authority = connection?.authenticationGeneration
        guard let reply = try? await owner.call("session.list", [
            "profile": profile, "title": Self.mainChatTitle, "include_hidden": true,
        ]), !Task.isCancelled, gateway === owner, connection?.server == server,
            connection?.authenticationGeneration == authority, attachEpoch == epoch else { return .none }
        let rows = reply["sessions"] as? [[String: Any]] ?? []
        guard let row = rows.first(where: { ($0["title"] as? String ?? Self.mainChatTitle) == Self.mainChatTitle }),
              let id = row["id"] as? String else {
            mainKey = nil; mainRoot = nil
            return .some(nil)
        }
        mainRoot = id
        mainKey = (row["resolved_id"] as? String) ?? id
        mainUnread = row["unread"] as? Bool ?? false
        return .some(mainKey)
    }

    private static func mainAdoptedKey(_ address: String, _ profile: String) -> String { "hermes.mainChatAdopted.\(address)|\(profile)" }
    private static func mainAdopted(_ address: String, _ profile: String) -> Bool {
        UserDefaults.standard.bool(forKey: mainAdoptedKey(address, profile))
    }
    private static func markMainAdopted(_ address: String, _ profile: String) {
        UserDefaults.standard.set(true, forKey: mainAdoptedKey(address, profile))
    }

    private static func clearChatKey(for address: String, profile: String) {
        var map = chatKeyMap()
        map[address + "|" + profile] = nil
        if let data = try? JSONEncoder().encode(map), let raw = String(data: data, encoding: .utf8) {
            Keychain.set(raw, forKey: chatKeyItem)
        }
    }

    /// Opens the profile's Main Chat: its own session when the host has one,
    /// a fresh canonical one otherwise.
    func openMainChat() {
        if let key = mainKey { switchSession(to: key); return }
        createAsMain = true
        startNewSession()
    }

    private static func savedChatKey(for address: String, profile: String) -> String? {
        chatKeyMap()[address + "|" + profile]
    }

    private static func saveChatKey(_ key: String, for address: String, profile: String) {
        var map = chatKeyMap()
        map[address + "|" + profile] = key
        if let data = try? JSONEncoder().encode(map),
           let raw = String(data: data, encoding: .utf8) {
            Keychain.set(raw, forKey: chatKeyItem)
        }
    }

    private struct MutationScope: Equatable {
        let server: StoredHermesServer?
        let authority: UUID?
        let profile: String
    }

    private var mutationScope: MutationScope {
        MutationScope(server: connection?.server, authority: connection?.authenticationGeneration, profile: profile)
    }

    private func mutationIsCurrent(_ scope: MutationScope) -> Bool {
        mutationScope == scope && !Task.isCancelled
    }

    /// Refuse destructive operations while the original conversation owns a
    /// pending local prompt. A corrupt queue also fails closed.
    private func canRemoveSession(_ key: String) -> Bool {
        guard let server = connection?.server else { return true }
        let target = OutgoingTarget(server: server, session: key)
        if parkedApprovals.contains(where: { $0.target == target && $0.state == .waiting }) {
            sessionNotice = "Check this conversation's pending approval before archiving or deleting it."
            return false
        }
        do {
            if try cache.outgoingIndex().contains(where: {
                $0.target == target && $0.delivery.isPending
            }) {
                sessionNotice = "Review this chat's pending messages in Settings before archiving or deleting it."
                return false
            }
            return true
        } catch {
            sessionNotice = "The pending message queue could not be read. The chat has not been changed."
            return false
        }
    }

    /// One fenced session mutation (rename, archive,
    /// pin): read the mutation snapshot, then PATCH
    /// with its revision. A conflict is never resent —
    /// the list simply refreshes.
    private func mutateSession(_ key: String, fields: [String: Any], scope: MutationScope) async -> Bool {
        guard mutationIsCurrent(scope), let connection, let server = scope.server else { return false }
        guard let (data, response) = try? await connection.signedRequest(
            path: "api/sessions/\(key)/mutation-snapshot",
            query: [URLQueryItem(name: "profile", value: scope.profile)], stored: server),
              mutationIsCurrent(scope),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let snapshot = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              snapshot["session_id"] as? String == key,
              (snapshot["exists"] as? Bool) == true,
              let revision = snapshot["runtime_revision"] as? Int else { return false }
        var body = fields
        body["request_id"] = UUID().uuidString
        body["expected_revision"] = revision
        if let generation = snapshot["runtime_generation"] as? Int {
            body["expected_generation"] = generation
        }
        body["profile"] = scope.profile
        guard mutationIsCurrent(scope),
              let (_, patchResponse) = try? await connection.signedRequest(
                path: "api/sessions/\(key)", method: "PATCH", json: body, stored: server),
              mutationIsCurrent(scope) else { return false }
        return (patchResponse as? HTTPURLResponse)?.statusCode == 200
    }

    // MARK: - Conversation controls

    struct ConversationActionTarget: Equatable {
        let key: String
        let profile: String
        fileprivate let epoch: Int
    }

    var conversationActionTarget: ConversationActionTarget? {
        guard attached, let key = currentKey, key == storedKey, !isMainChat(key),
              !pendingSessions.contains(key) else { return nil }
        return ConversationActionTarget(key: key, profile: profile, epoch: attachEpoch)
    }

    func archiveCurrentConversation(_ target: ConversationActionTarget) {
        guard conversationActionTarget == target else { sessionNotice = "Chat changed. Open the menu again."; return }
        archiveSession(target.key)
    }

    func deleteCurrentConversation(_ target: ConversationActionTarget) {
        guard conversationActionTarget == target else { sessionNotice = "Chat changed. Open the menu again."; return }
        deleteSession(target.key)
    }

    struct ControlTarget: Equatable {
        let session: String
        let profile: String
        fileprivate let epoch: Int
        fileprivate let socketID: UUID
    }

    private var controlSocketID = UUID()

    var controlTarget: ControlTarget? {
        guard attached, gateway.canonical, let runtimeID else { return nil }
        return ControlTarget(session: runtimeID, profile: profile, epoch: attachEpoch, socketID: controlSocketID)
    }

    /// Whose accounts a connector page is showing. It survives a dropped socket
    /// and a chat switch; a different server or profile is a different scope.
    struct ConnectorScope: Equatable {
        let server: StoredHermesServer
        let profile: String
    }

    var connectorScope: ConnectorScope? {
        guard gateway.isOpen, gateway.canonical, let connection, connection.state == .connected,
              let server = connection.server else { return nil }
        return ConnectorScope(server: server, profile: profile)
    }

    /// Account-owned connector calls. They need the socket, not an open chat,
    /// and a reply is dropped if the server or profile changed while it was out.
    func connectorRPC(_ request: ConnectorRequest, scope: ConnectorScope) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard connectorScope == scope else { throw ControlFailure.changed }
        if case .connect(let slug, _) = request, !ConnectorRequest.isSlug(slug) { throw ControlFailure.changed }
        let result = try await gateway.call(request.method, request.parameters(profile: scope.profile),
                                            timeout: request.timeout)
        try Task.checkCancellation()
        guard connection?.server == scope.server, profile == scope.profile else { throw ControlFailure.changed }
        return result
    }

    // MARK: Connection requests from the agent

    /// The agent asked for a service while working and is waiting for it.
    @Published private var connectionOffer: ConnectorOperation?
    private var offerSession: String?

    /// Shown only in the chat that asked.
    var openConnectionOffer: ConnectorOperation? {
        guard let offerSession, offerSession == runtimeID else { return nil }
        return connectionOffer
    }

    private func adoptConnectionOffer(_ payload: [String: Any]) {
        guard let next = ConnectorOperation(payload), let runtimeID else { return }
        if let current = connectionOffer, current.id == next.id {
            let merged = current.merging(next)
            connectionOffer = Self.isOpenOffer(merged) ? merged : nil
        } else if payload["target"] == nil, Self.isOpenOffer(next) {
            offerSession = runtimeID
            connectionOffer = next
        }
    }

    /// Only account sign-ins are offered here; installs need the computer.
    static func isOpenOffer(_ operation: ConnectorOperation) -> Bool {
        !operation.settled && !operation.targets.isEmpty
            && operation.targets.allSatisfy { $0.kind == "connector" }
            && operation.targets.contains { [.pending, .initiated].contains($0.state) }
    }

    /// The browser came back: ask the host to look now instead of at its next tick.
    func connectionOfferReturned(_ operation: ConnectorOperation) {
        sendOffer("connectors.operation.wake", operation, result: nil)
    }

    /// Declining is an answer, so the agent carries on without the service.
    func declineConnectionOffer(_ operation: ConnectorOperation) {
        let rows = operation.targets.filter { [.pending, .initiated].contains($0.state) }
            .map { ["name": $0.name, "status": "skipped"] }
        sendOffer("connection.respond", operation, result: ["targets": rows])
        if connectionOffer?.id == operation.id { connectionOffer = nil }
    }

    private func sendOffer(_ method: String, _ operation: ConnectorOperation, result: [String: Any]?) {
        guard let offerSession, offerSession == runtimeID else { return }
        var params: [String: Any] = ["profile": profile, "op_id": operation.id,
                                     "owner": ["type": "session", "session_id": offerSession]]
        if let result { params["result"] = result }
        let owner = gateway
        Task { _ = try? await owner.call(method, params, timeout: 15) }
    }

    /// Level 0 status reads for Devices and Browser settings. The method and
    /// parameters come only from `HostStatusRead`, so this entry point cannot
    /// start, stop, take over or connect anything. The reply is dropped if the
    /// socket, server or sign-in changed while it was in flight.
    func readOnlyStatusRPC(_ read: HostStatusRead, profile: String) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard read.transport == .rpc, let method = read.rpcMethod,
              let connection, let server = connection.server,
              connection.state == .connected else { throw ControlFailure.changed }
        let owner = gateway
        let auth = connection.authenticationGeneration
        let result = try await owner.call(method, read.rpcParams(profile: profile), timeout: 10)
        try Task.checkCancellation()
        guard self.connection === connection, gateway === owner, connection.server == server,
              connection.authenticationGeneration == auth,
              connection.state == .connected else { throw ControlFailure.changed }
        return result
    }

    /// Read the configured exceptions only when the Permissions page asks.
    /// No history-derived grants, config mutation, or full-config cache.
    func configuredCommandRules(for target: ControlTarget) async -> ConfiguredCommandRules {
        guard !Task.isCancelled, controlTarget == target,
              let connection, connection.state == .connected,
              let server = connection.server else { return .unavailable }
        let owner = gateway
        do {
            // Upstream config.get's full getter is profile-scoped. It has no
            // dedicated command_allowlist getter; discard all other fields.
            let reply = try await owner.call("config.get", ["key": "full", "profile": target.profile], timeout: 8)
            guard !Task.isCancelled, self.connection === connection,
                  gateway === owner, controlTarget == target, connection.state == .connected, connection.server == server else { return .unavailable }
            return ConfiguredCommandRules.parse(reply)
        } catch {
            return .unavailable
        }
    }

    /// Explicit read. Old or unauthorized hosts remain unavailable/read-only.
    func hostCommandGrants(for target: ControlTarget, scope: HostCommandGrantScope) async -> HostCommandGrantSnapshot {
        guard !Task.isCancelled, controlTarget == target,
              let connection, connection.state == .connected,
              let server = connection.server else { return .unavailable }
        let owner = gateway
        let method: String
        var params: [String: Any] = ["profile": target.profile]
        switch scope {
        case .session:
            method = "approval.session_grants.list"
            params["session_id"] = target.session
        case .permanent:
            method = "approval.permanent_grants.list"
        }
        do {
            let reply = try await owner.call(method, params, timeout: 8)
            guard !Task.isCancelled, self.connection === connection,
                  gateway === owner, controlTarget == target,
                  connection.state == .connected, connection.server == server else { return .unavailable }
            return HostCommandGrantSnapshot.parse(reply, scope: scope)
        } catch {
            return .unavailable
        }
    }

    private var grantRemovalInFlight = false

    /// A single explicitly confirmed attempt. Never automatically resend a mutation,
    /// even when the response is lost. The caller must refresh independently.
    func revokeHostCommandGrant(for target: ControlTarget, scope: HostCommandGrantScope,
                                snapshot: HostCommandGrantSnapshot,
                                grant: HostCommandGrantInventory.Grant) async -> HostCommandGrantMutationOutcome {
        guard !Task.isCancelled, !grantRemovalInFlight, controlTarget == target,
              let connection, connection.state == .connected, let server = connection.server,
              let ticket = snapshot.ticket,
              snapshot.canRemove(grant, scope: scope) else { return .notSent }
        let owner = gateway
        let method = scope == .session ? "approval.session_grants.revoke" : "approval.permanent_grants.revoke"
        var params: [String: Any] = [
            "profile": target.profile, "grant_id": grant.id, "expected_revision": ticket.revision,
            scope == .session ? "session_fence" : "profile_fence": ticket.fence
        ]
        if scope == .session { params["session_id"] = target.session }
        grantRemovalInFlight = true
        defer { grantRemovalInFlight = false }
        do {
            let reply = try await owner.call(method, params, timeout: 12)
            guard !Task.isCancelled, self.connection === connection, gateway === owner,
                  controlTarget == target, connection.state == .connected,
                  connection.server == server else { return .unconfirmed }
            return HostCommandGrantMutationOutcome.parse(reply, scope: scope, before: snapshot, selected: grant)
        } catch {
            return .unconfirmed
        }
    }

    struct ModelOptions: Decodable {
        struct Provider: Decodable, Identifiable {
            let slug: String
            let name: String
            let models: [String]
            let aliases: [String]?
            var id: String { slug }

            func matches(_ provider: String?) -> Bool {
                guard let provider else { return false }
                return ((aliases ?? []) + [slug]).contains { alias in
                    provider == alias || provider == "custom:\(alias)"
                }
            }
        }
        let providers: [Provider]
        let model: String?
        let provider: String?

        static func label(for id: String) -> String {
            let name = String(id.split(separator: "/").last ?? Substring(id))
            // Names are display-only; send the full host ID, including any namespace or variant.
            let words = name.replacingOccurrences(of: "(?<=\\d)[-_](?=\\d(?!\\d))", with: ".", options: .regularExpression)
                .split(whereSeparator: { $0 == "-" || $0 == "_" })
            let known = ["gpt": "GPT", "glm": "GLM", "kimi": "Kimi", "qwen": "Qwen", "deepseek": "DeepSeek",
                         "minimax": "MiniMax", "llama": "Llama", "mistral": "Mistral", "gemini": "Gemini"]
            return words.map { known[$0.lowercased()] ?? ($0.first.map { String($0).uppercased() } ?? "") + $0.dropFirst() }
                .joined(separator: " ")
        }
    }

    enum ControlFailure: LocalizedError {
        case changed, busy, unavailable, unconfirmed, catalogTimeout
        var errorDescription: String? {
            switch self {
            case .changed: "Chat changed. Open the menu again."
            case .busy: "Wait for the current reply to finish first."
            case .unavailable: "This action is unavailable on the current connection."
            case .unconfirmed: "The Mac didn’t confirm the change. Check the chat before trying again."
            case .catalogTimeout: "The Mac took too long to load models. Try again."
            }
        }
    }

    enum ControlResult: Equatable {
        case changed, noChange, deferred
        case confirm(token: String, message: String)
    }

    private var modelCatalog: (target: ControlTarget, server: StoredHermesServer, model: String?, date: Date, options: ModelOptions)?
    static let modelCatalogTimeout: TimeInterval = 8
    static let modelCatalogLifetime: TimeInterval = 30

    func modelOptions(for target: ControlTarget) async throws -> ModelOptions {
        try Task.checkCancellation()
        guard controlTarget == target, let server = connection?.server else { throw ControlFailure.changed }
        if let cache = modelCatalog, cache.target == target, cache.server == server,
           cache.model == currentModel, Date().timeIntervalSince(cache.date) < Self.modelCatalogLifetime {
            return cache.options
        }
        let model = currentModel
        let reply: [String: Any]
        do {
            reply = try await gateway.call("model.options", ["session_id": target.session,
                        "profile": target.profile, "explicit_only": true], timeout: Self.modelCatalogTimeout)
        } catch let failure as HermesRPCError where failure.code == -2 {
            throw ControlFailure.catalogTimeout
        }
        try Task.checkCancellation()
        guard controlTarget == target, connection?.server == server, currentModel == model else { throw ControlFailure.changed }
        let options = try JSONDecoder().decode(ModelOptions.self, from: JSONSerialization.data(withJSONObject: reply))
        modelCatalog = (target, server, model, Date(), options)
        return options
    }

    func changeModel(in target: ControlTarget, model: String, provider: String,
                     confirm: String? = nil) async throws -> ControlResult {
        var payload = ["model": model, "provider": provider]
        if let confirm { payload["confirm"] = confirm }
        let result = try await performControl(in: target, operation: "model", payload: payload)
        modelCatalog = nil
        return result
    }

    private var manualCompaction: (id: UUID, target: ControlTarget)?

    func compactConversation(in target: ControlTarget) async throws -> ControlResult {
        try await withManualCompaction(in: target) {
            try await performControl(in: target, operation: "compress", payload: [:])
        }
    }

    func withManualCompaction(in target: ControlTarget,
                              perform: () async throws -> ControlResult) async throws -> ControlResult {
        guard controlTarget == target else { throw ControlFailure.changed }
        guard !isStreaming, !sessionRunning, !placeholderPending, manualCompaction == nil else {
            throw ControlFailure.busy
        }
        let id = UUID()
        manualCompaction = (id, target)
        refreshStatus()
        defer {
            if manualCompaction?.id == id {
                manualCompaction = nil
                refreshStatus()
            }
        }
        return try await perform()
    }

    private func performControl(in target: ControlTarget, operation: String,
                                payload: [String: String]) async throws -> ControlResult {
        guard controlTarget == target else { throw ControlFailure.changed }
        guard !isStreaming, !sessionRunning, !placeholderPending else { throw ControlFailure.busy }
        guard let connection else { throw ControlFailure.unavailable }
        let (data, response) = try await connection.signedRequest(
            path: "api/sessions/\(target.session)/mutation-snapshot",
            query: [URLQueryItem(name: "profile", value: target.profile)])
        guard controlTarget == target else { throw ControlFailure.changed }
        guard !isStreaming, !sessionRunning, !placeholderPending else { throw ControlFailure.busy }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let snapshot = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              snapshot["session_id"] as? String == target.session,
              snapshot["exists"] as? Bool == true,
              let revision = snapshot["runtime_revision"] as? Int,
              let generation = snapshot["runtime_generation"] as? Int else { throw ControlFailure.unavailable }
        let reply: [String: Any]
        do {
            reply = try await gateway.call("session.mutate", [
                "session_id": target.session, "profile": target.profile, "request_id": UUID().uuidString,
                "operation": operation, "payload": payload,
                "expected_revision": revision, "expected_generation": generation,
            ], timeout: operation == "compress" ? 180 : 30)
        } catch let error as HermesRPCError where error.message == "session_busy" {
            throw ControlFailure.busy
        } catch {
            // A lost receipt is not a rejection. Never automatically repeat a mutation.
            throw ControlFailure.unconfirmed
        }
        guard controlTarget == target else { throw ControlFailure.changed }
        guard reply["session_id"] as? String == target.session,
              reply["operation"] as? String == operation else { throw ControlFailure.unconfirmed }
        switch reply["status"] as? String {
        case "confirmation_required":
            guard operation == "model", let token = reply["confirm"] as? String,
                  let message = reply["confirm_message"] as? String else { throw ControlFailure.unconfirmed }
            return .confirm(token: token, message: message)
        case "noop": return .noChange
        case "deferred": return .deferred
        default:
            guard reply["revision"] as? Int != nil else { throw ControlFailure.unconfirmed }
            if operation == "compress" {
                guard reply["message_count"] as? Int != nil else { throw ControlFailure.unconfirmed }
                refreshSessions()
            } else {
                guard let model = reply["model"] as? String, !model.isEmpty else { throw ControlFailure.unconfirmed }
                currentModel = model
                if let shownID { knownModels[shownID] = model }
            }
            if let next = reply["execution_generation"] as? Int { self.generation = max(next, self.generation ?? next) }
            return .changed
        }
    }

    func renameSession(_ key: String, title: String) {
        let scope = mutationScope
        Task {
            if await mutateSession(key, fields: ["title": title], scope: scope) {
                refreshSessions()
            }
        }
    }

    /// How the host answered a sidebar mutation.
    enum SessionMutationResult: Equatable {
        case done
        /// Already gone from the host: the same outcome the reader wanted.
        case absent
        case refused(String)
    }

    /// The request for one mutation, verified against the installed host's
    /// REST routes: archive is PATCH `api/sessions/{id}` (a sidebar write), delete
    /// is DELETE `api/sessions/{id}` with the fence in the query. Both carry
    /// the profile and the revision and generation read from the snapshot.
    static func mutationRequest(operation: String, key: String, profile: String,
                                revision: Int, generation: Int?, requestID: String)
        -> (method: String, query: [URLQueryItem], json: Any?) {
        if operation == "delete" {
            var query = [URLQueryItem(name: "profile", value: profile),
                         URLQueryItem(name: "request_id", value: requestID),
                         URLQueryItem(name: "expected_revision", value: String(revision))]
            if let generation { query.append(URLQueryItem(name: "expected_generation", value: String(generation))) }
            return ("DELETE", query, nil)
        }
        var body: [String: Any] = ["archived": true, "profile": profile,
                                   "request_id": requestID, "expected_revision": revision]
        if let generation { body["expected_generation"] = generation }
        return ("PATCH", [], body)
    }

    /// The host's refusal in the reader's words.
    static func refusalText(status: Int, detail: String) -> String {
        switch detail {
        case "session_busy": return "It is still replying. Stop it first."
        case "session_pinned": return "It is pinned."
        case "not_found": return "The host no longer has it."
        case "permission_denied", "profile_mismatch": return "This sign-in cannot change it."
        case "storage_unavailable": return "The host could not reach its storage. Try again."
        default: return status == 401 ? "Sign in again, then retry." : "The host said no (\(status))."
        }
    }

    private func performMutation(_ key: String, operation: String, scope: MutationScope) async -> SessionMutationResult {
        guard mutationIsCurrent(scope) else { return .refused("Server or profile changed.") }
        if let override = mutationOverride { return await override(key, operation) }
        guard let connection, let server = scope.server else { return .refused("Not connected.") }
        func detail(_ data: Data) -> String {
            ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["detail"] as? String ?? ""
        }
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/sessions/\(key)/mutation-snapshot",
                query: [URLQueryItem(name: "profile", value: scope.profile)], stored: server)
            guard mutationIsCurrent(scope) else { return .refused("Server or profile changed.") }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let snapshot = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .refused(Self.refusalText(status: status, detail: detail(data)))
            }
            guard snapshot["session_id"] as? String == key, let exists = snapshot["exists"] as? Bool else {
                return .refused("The host did not identify this session.")
            }
            if !exists { return operation == "delete" ? .absent : .refused("The host no longer has it.") }
            guard let revision = snapshot["runtime_revision"] as? Int,
                  mutationIsCurrent(scope), canRemoveSession(key) else {
                return .refused("The session revision or pending queue could not be verified.")
            }
            let plan = Self.mutationRequest(operation: operation, key: key, profile: scope.profile,
                                            revision: revision,
                                            generation: snapshot["runtime_generation"] as? Int,
                                            requestID: UUID().uuidString)
            let (body, reply) = try await connection.signedRequest(
                path: "api/sessions/\(key)", method: plan.method, json: plan.json, query: plan.query, stored: server)
            guard mutationIsCurrent(scope) else { return .refused("Server or profile changed.") }
            let code = (reply as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { return .refused(Self.refusalText(status: code, detail: detail(body))) }
            return .done
        } catch {
            return .refused("Could not reach the host.")
        }
    }

    /// Archives a chat. The row leaves the list at once; it comes back, where
    /// it was, if the host refuses. The saved copy goes only on success.
    func archiveSession(_ key: String) {
        guard !pendingSessions.contains(key), !isMainChat(key), canRemoveSession(key) else { return }
        let scope = mutationScope
        let token = reserveMutation(key)
        let held = takeRow(key)
        if key == currentKey { openMainChat() }
        Task { @MainActor in
            defer { releaseMutation(key, token: token) }
            let result = await performMutation(key, operation: "archive", scope: scope)
            guard mutationIsCurrent(scope) else { return }
            switch result {
            case .done, .absent:
                forget(key)
                refreshSessions()
            case .refused(let why):
                restoreRow(held)
                sessionNotice = "Could not archive this chat. \(why)"
            }
        }
    }

    /// Deletes a chat for good. The row leaves at once and the app lets go of
    /// the chat; nothing saved is removed unless the host confirms, and a
    /// refusal puts the row back.
    func deleteSession(_ key: String) {
        guard !pendingSessions.contains(key), !isMainChat(key), canRemoveSession(key) else { return }
        let scope = mutationScope
        let token = reserveMutation(key)
        let held = takeRow(key)
        if key == currentKey { openMainChat() }
        Task { @MainActor in
            defer { releaseMutation(key, token: token) }
            // The fenced host DELETE decides whether the original session
            // is busy. Never send session.close through a replacement socket.
            let result = await performMutation(key, operation: "delete", scope: scope)
            guard mutationIsCurrent(scope) else { return }
            switch result {
            case .done, .absent:
                forget(key)
                refreshSessions()
            case .refused(let why):
                restoreRow(held)
                sessionNotice = "Could not delete this chat. \(why)"
            }
        }
    }

    private func takeRow(_ key: String) -> (row: HermesSessionRow, index: Int)? {
        guard let index = sessions.firstIndex(where: { $0.id == key }) else { return nil }
        provisionalRows[key] = nil
        return (sessions.remove(at: index), index)
    }

    private func restoreRow(_ held: (row: HermesSessionRow, index: Int)?) {
        guard let held, !sessions.contains(where: { $0.id == held.row.id }) else { return }
        sessions.insert(held.row, at: min(held.index, sessions.count))
    }

    /// Test seam: replaces the network call, never the logic around it.
    var mutationOverride: ((String, String) async -> SessionMutationResult)?

    /// The saved copy and any parked run of a chat that no longer is one.
    private func forget(_ key: String) {
        guard let address = connection?.server?.address else { return }
        let id = Self.cacheID(address, profile, key)
        if let server = connection?.server,
           let scope = ComposerDraftScope(server: server, conversation: id) {
            composerDrafts.remove(scope)
        }
        cache.remove(id, owner: connection?.server.map(ConversationOwner.init))
        dropBackground(id)
        forgetParkedApprovals(id)
        if Self.savedChatKey(for: address, profile: profile) == key { Self.clearChatKey(for: address, profile: profile) }
    }

    /// Moves the chat to the connection's current
    /// profile: drops the old profile's session and
    /// attaches to the new one's.
    func resetServerIdentity() {
        composerDrafts.removeAll()
        cancelSessionListRefresh()
        approvalRecoveryTarget = nil
        parkedApprovalBook = ParkedApprovalBook()
        // Detach can emit a final row; it must not be persisted under the
        // newly selected server's identity.
        shownID = nil
        detach()
        dropAllBackground()
        knownRequestMessages.removeAll()
        requestsByMessage.removeAll()
        pendingWithdrawals.removeAll()
        delegation = DelegationLedger()
        knownModels.removeAll()
        provisionalRows.removeAll()
        pendingMutationTokens.removeAll()
        pendingSessions.removeAll()
        sessions = []
        sessionsStatus = .idle
        mainKey = nil; mainRoot = nil; mainUnread = false
        createAsMain = false
        shownID = nil
        cache.lastID = nil
        presence?.shownConversation = nil
        AttachmentImages.shared.purge()
        onReplaceAll?([])
        viewRestore = ViewRestore()
    }

    func switchProfile() {
        cancelSessionListRefresh()
        approvalRecoveryTarget = nil
        parkedApprovalBook = ParkedApprovalBook()
        // Settings has already changed the profile on connection; do not
        // park the old runtime or save its draft under the replacement.
        shownID = nil
        detach()
        dropAllBackground()
        pendingMutationTokens.removeAll()
        pendingSessions.removeAll()
        provisionalRows.removeAll()
        sessions = []
        sessionsStatus = .idle
        mainKey = nil; mainRoot = nil; mainUnread = false
        knownRequestMessages = [:]
        requestsByMessage = [:]
        shownID = nil
        onReplaceAll?([])
        viewRestore = ViewRestore()
        attach()
    }

    /// The bytes of a file the host keeps, in one scope. The server, profile
    /// and session come from the scope captured with the request; the
    /// current connection is used only when it is that same server and
    /// profile, and the session id sent is the scoped one, never the
    /// active conversation's.
    func fileData(at path: String, scope: AttachmentScope) async -> Data? {
        await attachmentRead(at: path, scope: scope).data
    }

    func attachmentRead(at path: String, scope: AttachmentScope) async -> AttachmentReadResult {
        guard let connection, connection.state == .connected, let server = connection.server,
              server.address == scope.server, server.username == scope.username,
              server.installID == scope.installID,
              connection.currentProfile == scope.profile,
              !scope.session.isEmpty else { return .unavailable }
        let authority = connection.authenticationGeneration
        let query: [URLQueryItem] = [
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "profile", value: scope.profile),
            URLQueryItem(name: "session_id", value: scope.session),
        ]
        func isCurrent() -> Bool {
            !Task.isCancelled && self.connection === connection && connection.server == server &&
            connection.currentProfile == scope.profile && connection.authenticationGeneration == authority
        }
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/fs/read-data-url", query: query, stored: server)
            guard isCurrent(), let http = response as? HTTPURLResponse else { return .unavailable }
            guard http.statusCode == 200 else { return AttachmentReadResult.failure(status: http.statusCode) }
            guard data.count <= 24_000_000,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let url = object["dataUrl"] as? String,
                  let bytes = AttachmentImages.data(fromDataURL: url) else { return .unavailable }
            return .bytes(bytes)
        } catch {
            guard isCurrent(), let error = error as? URLError else { return .unavailable }
            switch error.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost: return .retryable
            default: return .unavailable
            }
        }
    }

    /// The bytes of a picture the host keeps, by the route the Desktop client
    /// shows transcript images with. Nil when it cannot be read.
    func imageData(at path: String, scope: AttachmentScope) async -> Data? {
        await fileData(at: path, scope: scope)
    }

    // One scoped, coalescing catch-up read. The socket remains responsible
    // for live reply deltas; the durable page fills desktop-originated gaps.
    private var transcriptTask: Task<Void, Never>?
    private var transcriptReadID = UUID()
    private var transcriptDirty = false
    private var transcriptRetry = false

    private func cancelRecentTranscript() {
        transcriptReadID = UUID()
        transcriptTask?.cancel()
        transcriptTask = nil
        transcriptDirty = false
        transcriptRetry = false
    }

    private func requestRecentTranscript(retryIfUnchanged: Bool = false) {
        guard attached, let connection, let server = connection.server,
              let key = storedKey, let runtime = runtimeID, let shownID,
              Self.cacheID(server.address, profile, key) == shownID else { return }
        transcriptDirty = true
        transcriptRetry = transcriptRetry || retryIfUnchanged
        guard transcriptTask == nil else { return }
        let id = UUID(), epoch = attachEpoch, profile = self.profile
        transcriptReadID = id
        transcriptTask = Task { @MainActor [weak self, weak connection] in
            guard let self, let connection else { return }
            defer { if self.transcriptReadID == id { self.transcriptTask = nil } }
            while self.transcriptDirty, !Task.isCancelled, self.transcriptReadID == id {
                self.transcriptDirty = false
                let retry = self.transcriptRetry
                self.transcriptRetry = false
                // Allow a just-announced turn to commit its prompt; bursts of
                // session updates collapse into one read, not one per token.
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard self.attachEpoch == epoch, self.attached, self.runtimeID == runtime,
                      self.storedKey == key, self.shownID == shownID,
                      self.connection === connection, connection.server == server else { return }
                do {
                    let incoming = try await self.loadTranscript(connection: connection, server: server, profile: profile, key: key)
                    guard !Task.isCancelled, self.transcriptReadID == id, self.attachEpoch == epoch,
                          self.attached, self.runtimeID == runtime, self.storedKey == key,
                          self.shownID == shownID, self.connection === connection,
                          connection.server == server else { return }
                    let current = self.provideMessages?() ?? []
                    let merged = ConversationMerge.mergeRecent(current: current, incoming: incoming,
                                                               streamingID: self.streamingMessageID,
                                                               replyAnchorID: self.lastAnchorID)
                    if !ConversationMerge.isUnchanged(merged, current) {
                        self.onReplaceAll?(merged)
                    } else if retry, !self.transcriptDirty {
                        // One additional catch-up for a boundary that raced
                        // persistence. No open-ended polling on quiet chats.
                        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                        guard self.transcriptReadID == id, !Task.isCancelled else { return }
                        self.transcriptDirty = true
                    }
                } catch {
                    // A read failure is not a turn failure. The next scoped
                    // boundary/foreground read can recover it; never resend.
                }
            }
        }
    }

    private func loadTranscript(connection: HermesConnection, server: StoredHermesServer,
                                profile: String, key: String) async throws -> [ChatMessage] {
        let (data, response) = try await connection.signedRequest(
            path: "api/sessions/\(key)/messages",
            query: [URLQueryItem(name: "profile", value: profile),
                    URLQueryItem(name: "order", value: "latest"),
                    URLQueryItem(name: "limit", value: "100"),
                    URLQueryItem(name: "include_compacted", value: "true")],
            stored: server, allowRelogin: false)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let rows = Self.rows(from: data) else { return [] }
        // Exact stored submission ids recover receipts the replay missed.
        if connection.server == server, self.profile == profile {
            reconcileOutgoingFromHistory(rows, conversation: Self.cacheID(server.address, profile, key))
        }
        return Self.transcript(from: rows)
    }

    /// In-conversation search over what the screen holds plus up to
    /// `maxPages` older pages of this exact conversation. Read-only: fetched
    /// pages are never merged into the visible transcript. Returns nil when
    /// the conversation, account or socket changed while reading, so a
    /// stale answer is never shown for another conversation.
    func searchConversation(_ query: String, maxPages: Int = 5) async -> ChatInConversationSearch? {
        guard attached, let connection, let server = connection.server,
              let key = storedKey, let shownID,
              Self.cacheID(server.address, profile, key) == shownID else { return nil }
        let epoch = attachEpoch, profile = self.profile
        func current() -> Bool {
            attachEpoch == epoch && attached && storedKey == key && self.shownID == shownID
                && self.connection === connection && connection.server == server && self.profile == profile
        }
        let loaded = provideMessages?() ?? []
        var older: [ChatMessage] = []
        var cursor: String?
        var reachedStart = false
        for _ in 0..<max(0, maxPages) {
            guard let (data, response) = try? await connection.signedRequest(
                path: "api/sessions/\(key)/messages",
                query: ConversationHistoryPage.query(profile: profile, cursor: cursor),
                stored: server, allowRelogin: false) else { break }
            guard current() else { return nil }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let page = ConversationHistoryPage.parse(data) else { break }
            older = Self.transcript(from: page.rows) + older
            if !page.hasMore { reachedStart = true; break }
            guard page.canContinue else { break }
            cursor = page.nextCursor
        }
        guard current() else { return nil }
        return ChatInConversationSearch(query: query,
                                        messages: ChatInConversationSearch.combine(loaded: loaded, older: older),
                                        reachedStart: reachedStart)
    }

    /// A list answer may be the array itself or wrapped in
    /// an object; both are read tolerantly.
    private static func rows(from data: Data) -> [[String: Any]]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let array = object as? [[String: Any]] { return array }
        if let dict = object as? [String: Any] {
            for key in ["messages", "sessions", "items"] {
                if let array = dict[key] as? [[String: Any]] { return array }
            }
        }
        return nil
    }

    static func hostSaysRunning(_ reply: [String: Any]) -> Bool {
        if let running = reply["running"] as? Bool { return running }
        if let status = reply["status"] as? String, status == "streaming" || status == "running" { return true }
        return (reply["info"] as? [String: Any])?["running"] as? Bool ?? false
    }

    /// Tool calls at the tail of a transcript that nothing has answered yet:
    /// the work the host is in the middle of when a viewer joins late.
    static func unansweredTools(in rows: [[String: Any]]) -> [LiveTool] {
        var answered = Set<String>()
        for row in rows.reversed() {
            let role = row["role"] as? String
            if role == "tool", let id = row["tool_call_id"] as? String { answered.insert(id); continue }
            guard role == "assistant" else { if role == "user" { return [] }; continue }
            guard let calls = row["tool_calls"] as? [[String: Any]], !calls.isEmpty else { return [] }
            return calls.compactMap { call in
                guard let id = call["id"] as? String, !answered.contains(id),
                      let function = call["function"] as? [String: Any],
                      let name = function["name"] as? String else { return nil }
                var args: [String: String] = [:]
                if let raw = function["arguments"] as? String,
                   let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
                    args = liveArgs(object)
                }
                return LiveTool(id: id, name: name, args: args)
            }
        }
        return []
    }

    /// Tool arguments as the status line reads them: text values, the first
    /// text of a list, and for the `tool_call` bridge the first bridged call
    /// that is not the work-intent declaration (its name as `name`, its own
    /// arguments as `arg.<key>`). Nothing else of a call is kept.
    static func liveArgs(_ object: [String: Any]) -> [String: String] {
        func text(_ value: Any?) -> String? {
            if let string = value as? String { return string }
            if let list = value as? [Any] { return list.first as? String }
            return nil
        }
        var args: [String: String] = [:]
        for (key, value) in object { if let t = text(value) { args[key] = t } }
        func absorb(_ inner: Any?) {
            var inner = inner
            if let raw = inner as? String, let parsed = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) { inner = parsed }
            for (key, value) in (inner as? [String: Any]) ?? [:] { if let t = text(value) { args["arg." + key] = t } }
        }
        if let calls = object["calls"] as? [[String: Any]], !calls.isEmpty {
            if let chosen = calls.first(where: { !LiveStatus.isHiddenToolName($0["name"] as? String) }),
               let name = chosen["name"] as? String {
                if args["name"] == nil { args["name"] = name }
                absorb(chosen["arguments"] ?? chosen["args"])
            } else if args["name"] == nil, let name = calls.first?["name"] as? String {
                args["name"] = name
            }
        } else if object["name"] is String, object["arguments"] != nil {
            absorb(object["arguments"])
        }
        return args
    }

    /// Calls a contiguous event replay started and did not finish, in order.
    static func openTools(in events: [[String: Any]]) -> [LiveTool] {
        var open: [LiveTool] = []
        for event in events {
            let payload = event["payload"] as? [String: Any] ?? [:]
            switch event["type"] as? String {
            case "message.start", "message.complete": open.removeAll()
            case "tool.start":
                guard let id = ActivityWork.callID(payload), let name = payload["name"] as? String else { continue }
                let tool = liveTool(id: id, name: name, payload: payload)
                open.removeAll { $0.id == id }
                if !LiveStatus.isHiddenTool(tool) { open.append(tool) }
            case "tool.complete":
                guard let id = ActivityWork.callID(payload) else { continue }
                open.removeAll { $0.id == id }
            case "tool.progress":
                if let id = ActivityWork.callID(payload), let i = open.firstIndex(where: { $0.id == id }),
                   let message = payload["message"] as? String, !message.isEmpty { open[i].progress = message }
            default: continue
            }
        }
        return open
    }

    /// The conversation a list of host rows makes, by the same rules the
    /// live stream follows: his words, Hermes' replies and the host's own
    /// notices are messages. What Hermes wrote beside a tool call is
    /// progress, never conversation: the host seals exactly those words as
    /// commentary while they stream (`message.interim`), so a stored row
    /// that carries tool calls and words is classified by that structure,
    /// not by how its words look. A turn that ended with nothing but such
    /// progress has no reply, and none is made up: when the host did deliver
    /// a final answer it stored it as a row of its own.
    static func transcript(from rows: [[String: Any]]) -> [ChatMessage] {
        var out: [ChatMessage] = []
        var answered = false
        // What a failed-turn notice would offer to send again: the last user
        // row, if it was painted at all (a hidden wake is nobody's prompt).
        var prompt: ChatMessage?
        var origin: SilenceProjection.Origin = .unknown
        for row in rows {
            let message = chatMessage(from: row, deliveryOrigin: origin)
            if (row["role"] as? String) == "user" {
                prompt = (message?.isUser == true) ? message : nil
                let typed = SilenceProjection.origin(from: row)
                origin = typed != .unknown ? typed : (prompt != nil ? .interactive : .unknown)
            }
            guard var message else { continue }
            if message.isUser {
                answered = false
                out.append(message)
                // A message the provider refused stays on screen, with the host's own line under it.
                if let refusal = HostRow.refusalNotice(row) {
                    var line = ChatMessage(isUser: false, text: refusal)
                    line.notice = ChatNotice(kind: .refused, retry: nil)
                    line.serverID = message.serverID.map { $0 + "-notice" }
                    line.sentAt = message.sentAt
                    out.append(line)
                }
                continue
            }
            if var notice = message.notice {
                // The failure closes the prompt it follows; a reply to that
                // prompt means the failure belongs to an older turn.
                if notice.kind == .failedTurn, !answered, message.text.contains(ChatNotice.resendInvitation), let prompt {
                    notice.retry = HostRow.retryText(for: prompt)
                    message.notice = notice
                }
                answered = false
                out.append(message)
                continue
            }
            let calls = (row["tool_calls"] as? [[String: Any]]) ?? []
            if message.completion == nil, !calls.isEmpty { continue }
            if message.completion == nil {
                answered = true
                origin = .unknown
            }
            out.append(message)
        }
        return out
    }

    static func chatMessage(from row: [String: Any], deliveryOrigin: SilenceProjection.Origin = .unknown) -> ChatMessage? {
        guard let role = row["role"] as? String, role == "user" || role == "assistant" else { return nil }
        // The host projects some rows into display_content
        // — the text it shows its own desktop — while
        // content keeps the model-facing form. Show what
        // the host shows.
        // An explicitly empty display projection is authoritative too: falling
        // back to model-facing content can expose a prompt the host suppressed.
        var text: String
        if let projection = row["display_content"] {
            text = contentText(projection).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            text = contentText(row["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
            // Some projected rows carry their display text as `text` instead.
            if text.isEmpty, !(row["content"] is [[String: Any]]), !(row["content"] is [String: Any]) {
                text = contentText(row["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // Scaffolding for the model and wakes nobody typed are never painted.
        if HostRow.isHidden(row, text: text) { return nil }
        if let completion = DelegationCompletion.from(row: row) {
            var notice = ChatMessage(isUser: false, text: completion.title)
            notice.completion = completion
            notice.serverID = Self.rowIdentity(row)
            notice.sentAt = Self.rowTime(row)
            return notice
        }
        // A row the host wrote for itself is not his words, whatever its
        // text looks like: a user row is his only when it has no display
        // kind, or one of the few that are his (`HostRow.hisKinds`), so a
        // kind the host adds later never turns up as his bubble. The same
        // kinds on an assistant row are the host's notices, not Hermes' words.
        let kind = row["display_kind"] as? String
        if let kind, kind != HostRow.failedTurnKind, !HostRow.hisKinds.contains(kind) { return nil }
        guard !text.isEmpty else { return nil }
        if HostRow.isFailedTurn(row, text: text) {
            // Hermes closing a turn that did not finish: a quiet line, not a reply.
            var line = ChatMessage(isUser: false, text: text)
            line.notice = ChatNotice(kind: .failedTurn, retry: nil, detail: HostRow.failureDetail(row, headline: text))
            line.serverID = Self.rowIdentity(row)
            line.sentAt = Self.rowTime(row)
            return line
        }
        // A paste or file is written into the user's text by the host; it
        // becomes a card, and only what he typed stays as the bubble. What
        // the model was given instead of his words (a skill's whole body)
        // is taken off first.
        if role == "user" {
            text = HostRow.hisWords(text)
        } else {
            let typed = SilenceProjection.origin(from: row)
            guard let visible = SilenceProjection.final(text, origin: typed == .unknown ? deliveryOrigin : typed) else { return nil }
            text = visible
        }
        let split = role == "user" ? MessageAttachment.split(text) : (text, [])
        if split.0.isEmpty && split.1.isEmpty { return nil }
        var message = ChatMessage(isUser: role == "user", text: split.0)
        message.attachments = split.1
        message.serverID = Self.rowIdentity(row)
        message.sentAt = Self.rowTime(row)
        return message
    }

    /// The host's durable id for a row: `messageId`, or the stored `row_id`.
    static func rowIdentity(_ row: [String: Any]) -> String? {
        if let id = row["messageId"] as? String, !id.isEmpty { return id }
        if let n = row["row_id"] as? NSNumber { return "row-\(n)" }
        return row["row_id"] as? String
    }

    /// The host's own time for a row (seconds since 1970, or
    /// milliseconds), or nil: a row without one is never given a time.
    static func rowTime(_ row: [String: Any]) -> Date? {
        guard let raw = (row["timestamp"] as? NSNumber)?.doubleValue, raw.isFinite, raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw > 100_000_000_000 ? raw / 1000 : raw)
    }

    /// Content is a plain string, or an array of parts whose
    /// text parts join.
    private static func contentText(_ content: Any?) -> String {
        if let text = content as? String { return text }
        if let parts = content as? [[String: Any]] {
            return parts.compactMap { part in
                (part["type"] as? String) == "text" ? part["text"] as? String : nil
            }.joined(separator: "\n")
        }
        if let dict = content as? [String: Any] {
            if let kind = dict["type"] as? String, kind != "text" { return "" }
            return dict["text"] as? String ?? ""
        }
        return ""
    }

    // MARK: - Sending and stopping

    #if DEBUG
    /// Tests drive the real send path without a host connection.
    func attachForSubmissionTest() {
        attached = true
        restoreOutgoing()
        scheduleOutboxDrain()
    }

    // Exercise the real departure and cache handoff without a live socket.
    func switchForLayoutTest(to id: String, conversationID: String? = nil) {
        leaveCurrentConversation(park: true)
        // Restore the cache and outgoing queue under the new session,
        // not the stored key of the conversation we just left.
        storedKey = id
        runtimeID = id
        showCached(conversationID ?? id)
        attached = true
    }
    #endif

    /// Sends a message with files, photos or pastes. The host's own
    /// contract: images are queued for the next turn (`image.attach_bytes`),
    /// other files are staged and answered with the `@file:` reference that
    /// leads the text (`file.attach`). Returns false, having sent nothing
    /// and dropped what it had queued, when any step fails.
    ///
    /// A busy session contributes text with `session.steer` by default: the
    /// words join the turn that is running instead of starting another.
    /// Pictures cannot be steered (the host's steer carries text only), so
    /// a payload with attachments is queued as the next turn. A canonical
    /// steer is fenced to the execution generation the host reported; a
    /// legacy connection, or one that has not reported a generation yet,
    /// queues rather than guessing. An ambiguous reply is never re-sent,
    /// because a lost acknowledgement is not proof the words did not arrive.
    func submit(text: String, attachments: [ComposerAttachment]) async -> Bool {
        await deliver(text: text, attachments: attachments)
    }

    // MARK: Durable outgoing messages

    @Published private(set) var outboxRevision = 0

    private func outgoingChanged() { outboxRevision &+= 1 }

    /// List only this locally configured account's pending records, including
    /// profiles/conversations not currently attached. No network side effect.
    func pendingOutgoing() throws -> [OutgoingRecoverySummary] {
        guard let server = connection?.server else { return [] }
        return try cache.outgoingIndex().filter { $0.target.permitsRecovery(for: server) }
            .compactMap { OutgoingRecoverySummary($0, activeID: outboxActiveID) }
    }

    private func recoverableOutgoing(_ summary: OutgoingRecoverySummary) throws -> OutgoingRecord {
        guard let server = connection?.server,
              let record = try? cache.readOutgoing(summary.id),
              record.target == summary.target, record.target.permitsRecovery(for: server),
              record.message.delivery == summary.delivery,
              record.message.delivery?.isPending == true else {
            throw HermesFailure.failure("This message or its account has changed. Refresh the list.")
        }
        return record
    }

    /// Explicit local export only. The original attachment bytes and exact
    /// prompt are retained; credentials are not part of OutgoingRecord.
    func exportOutgoing(_ summary: OutgoingRecoverySummary) throws -> Data {
        try JSONEncoder().encode(recoverableOutgoing(summary))
    }

    func canOpenOutgoing(_ summary: OutgoingRecoverySummary) -> Bool {
        guard let server = connection?.server, summary.target.matchesOriginalProfile(server),
              let key = summary.target.sessionKey else { return false }
        return shownID == summary.target.conversation || mainKey == key || storedKey == key
            || sessions.contains(where: { $0.id == key })
    }

    @discardableResult
    func openOutgoing(_ summary: OutgoingRecoverySummary) -> Bool {
        guard (try? recoverableOutgoing(summary)) != nil, canOpenOutgoing(summary),
              let key = summary.target.sessionKey else { return false }
        if shownID != summary.target.conversation || shownOwner != connection?.server.map(ConversationOwner.init) {
            switchSession(to: key)
        }
        return true
    }

    /// The caller confirms the current displayed state. A waiting record
    /// which became uncertain while the dialog was open is never deleted
    /// under the less serious waiting-message confirmation.
    func discardRecoveredOutgoing(_ summary: OutgoingRecoverySummary) throws {
        let record = try recoverableOutgoing(summary)
        guard outboxActiveID != summary.id else {
            throw HermesFailure.failure("This message is currently being sent.")
        }
        try cache.removeOutgoing(summary.id)
        if let server = connection?.server, record.target.installID == server.installID {
            cache.removePendingEcho(summary.id, conversation: record.target.conversation,
                                    owner: ConversationOwner(server))
        }
        if outgoingTarget == record.target { onRemove?(summary.id) }
        outgoingChanged()
        scheduleOutboxDrain()
    }

    private var outboxDraining = false
    private var outboxActiveID: UUID?
    private var outboxConfirmedInFlight: Set<UUID> = []

    private var outgoingTarget: OutgoingTarget? {
        guard let server = connection?.server, shownOwner == ConversationOwner(server),
              let session = storedKey ?? Self.savedChatKey(for: server.address, profile: server.profileName),
              !session.isEmpty else { return nil }
        let target = OutgoingTarget(server: server, session: session)
        return shownID == target.conversation ? target : nil
    }

    var ideaOutgoingTarget: OutgoingTarget? {
        guard connection?.state == .connected else { return nil }
        return outgoingTarget
    }

    /// Inspect only the exact submission and owner. No text matching or
    /// inference from the most recent turn is allowed.
    func ideaEvidence(_ run: IdeaExecution) -> (OutgoingDelivery?, ActivityWork.Phase?) {
        guard let server = connection?.server, connection?.state == .connected,
              run.target.matchesOriginalProfile(server) else { return (nil, nil) }
        // Activity only binds a canonical work record by its execution and
        // admission/submission identities. Local optimistic records do not
        // establish running/completed.
        let matching = (presence?.activities ?? []).filter {
            $0.conversation == run.target.conversation &&
            $0.work?.submission == run.id.uuidString &&
            $0.work?.execution != nil
        }
        if matching.count == 1, let phase = matching.first?.work?.phase { return (nil, phase) }
        // Avoid repeated disk reads during unrelated streaming updates for
        // known admissions and completed turns. Missing activity is not a
        // new verdict.
        if run.state.terminal || run.state == .accepted || run.state == .running || run.state == .paused {
            return (nil, nil)
        }
        if let record = try? cache.readOutgoing(run.id), record.target == run.target {
            return (record.message.delivery, nil)
        }
        let messages = outgoingTarget == run.target ? (provideMessages?() ?? []) :
            (cache.load(run.target.conversation, owner: ConversationOwner(server))?.messages ?? [])
        // Pending cached echoes can outlive a discarded outbox file. Only a
        // positively accepted echo can recover a delivery verdict.
        let accepted = messages.contains { $0.id == run.id && $0.isUser && $0.delivery == .accepted }
        return (accepted ? .accepted : nil, nil)
    }

    func openIdeaConversation(_ target: OutgoingTarget) -> Bool {
        guard let server = connection?.server, connection?.state == .connected,
              target.matchesOriginalProfile(server), let key = target.sessionKey,
              FeedContextPolicy.validID(key),
              shownID == target.conversation || mainKey == key || storedKey == key ||
                sessions.contains(where: { $0.id == key }) else { return false }
        if shownID != target.conversation || shownOwner != ConversationOwner(server) {
            switchSession(to: key)
        }
        return true
    }

    /// Synchronous durable admission: if storage or scope fails, the caller
    /// keeps its composer text and original attachments. No network request.
    @discardableResult
    func enqueueOutgoing(_ message: ChatMessage, text: String, attachments: [ComposerAttachment],
                         expectedTarget: OutgoingTarget? = nil, forceQueue: Bool = false,
                         curatedIdeaID: String? = nil) -> Bool {
        guard let target = outgoingTarget, expectedTarget == nil || expectedTarget == target else {
            sessionNotice = "Connect to the intended conversation before sending. Your draft has not been cleared."
            return false
        }
        // Leave an oversized unsent draft intact rather than persisting a
        // record which cannot fit the transport's base64/JSON frame budget.
        guard text.utf8.count <= 1_000_000,
              attachments.allSatisfy({ $0.data.count <= 10_000_000 && $0.name.utf8.count <= 4096 }) else {
            sessionNotice = "The message or an attachment is too large to send. Your draft has not been cleared."
            return false
        }
        var local = message
        local.delivery = .waiting
        let record = OutgoingRecord(target: target, message: local, text: text,
                                    attachments: attachments.map(OutgoingAttachment.init),
                                    queuedOffline: forceQueue || !attached || connection?.state != .connected,
                                    curatedIdeaID: curatedIdeaID)
        guard !record.requiresIdeaReview else {
            sessionNotice = "This idea needs a new, reviewed request before it can be sent."
            return false
        }
        do { try cache.saveOutgoing(record, new: true) }
        catch {
            sessionNotice = "The outgoing message could not be saved securely. Your draft has not been cleared."
            return false
        }
        restoreOutgoingImageBytes(record)
        onAppend?(local)
        outgoingChanged()
        cache.lastID = target.conversation
        // Explicit permission to send this particular record now on an
        // older host with no install id; never automatically replay it later.
        scheduleOutboxDrain(explicit: attached ? local.id : nil)
        return true
    }

    private func restoreOutgoingImageBytes(_ record: OutgoingRecord) {
        for (item, shown) in zip(record.attachments, record.message.attachments) where item.kind == "image" {
            AttachmentImages.shared.remember(item.data, for: shown.displayKey(attachmentScope))
        }
    }

    private func restoreOutgoing() {
        guard let target = outgoingTarget else { return }
        guard let entries = try? cache.outgoingIndex() else {
            sessionNotice = "The saved outgoing queue could not be read. No pending messages will be sent."
            return
        }
        let scoped = entries.filter { $0.target == target }
        let ids = Set(scoped.map(\.id))
        // The successfully read durable queue is authoritative. A removed
        // pending echo (including one discarded through Recovery) must not
        // reappear from a stale transcript cache after relaunch.
        let current = provideMessages?() ?? []
        let kept = current.filter {
            !($0.serverID == nil && $0.delivery?.isPending == true && !ids.contains($0.id))
        }
        if kept.count != current.count { onReplaceAll?(kept) }
        for entry in scoped {
            guard let record = try? cache.readOutgoing(entry.id),
                  record.target == target, record.message.delivery == entry.delivery else {
                sessionNotice = "A saved outgoing message could not be read. Review it before sending."
                return
            }
            restoreOutgoingImageBytes(record)
            let id = record.message.id
            let state: OutgoingDelivery? = outboxActiveID == id ? .sending : record.message.delivery
            if (provideMessages?() ?? []).contains(where: { $0.id == id }) {
                onUpdate?(id) { $0.delivery = state }
            } else {
                var message = record.message
                message.delivery = state
                onAppend?(message)
            }
        }
        // An accepted receipt is persisted before the redundant outbox
        // copy can be removed. A failed disk write cannot become a resend.
        if scoped.contains(where: { $0.delivery == .accepted }),
           persistConversation(provideMessages?() ?? []) {
            for entry in scoped where entry.delivery == .accepted {
                try? cache.removeOutgoing(entry.id)
            }
        }
    }

    func retryWaitingOutgoing(_ id: UUID) {
        guard attached, connection?.state == .connected, let target = outgoingTarget,
              let entries = try? cache.outgoingIndex() else {
            sessionNotice = "Waiting for a connection to this conversation."
            return
        }
        let first = entries.first { $0.target == target && $0.delivery.isPending }
        guard first?.id == id, first?.delivery == .waiting else {
            sessionNotice = "An earlier message needs to be delivered or reviewed first."
            return
        }
        scheduleOutboxDrain(explicit: id)
    }

    @discardableResult
    func discardOutgoing(_ id: UUID) -> Bool {
        guard outboxActiveID != id, let target = outgoingTarget,
              let record = try? cache.readOutgoing(id), record.target == target,
              record.message.delivery?.isPending == true else { return false }
        do { try cache.removeOutgoing(id) }
        catch {
            sessionNotice = "The pending message could not be removed."
            return false
        }
        onRemove?(id)
        if let server = connection?.server {
            cache.removePendingEcho(id, conversation: target.conversation, owner: ConversationOwner(server))
        }
        outgoingChanged()
        scheduleOutboxDrain()
        return true
    }

    private func scheduleOutboxDrain(explicit: UUID? = nil) {
        guard !outboxDraining, attached, connection?.state == .connected, let target = outgoingTarget else { return }
        outboxDraining = true
        Task.immediate { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.outboxDraining = false
                self.outboxActiveID = nil
                // A switch during a suspended send cannot strand the new
                // conversation's queue. It gets its own fresh route.
                if self.outgoingTarget != target { self.scheduleOutboxDrain() }
            }
            while self.attached, self.connection?.state == .connected, self.outgoingTarget == target {
                guard let entries = try? self.cache.outgoingIndex() else {
                    self.sessionNotice = "The outgoing queue could not be read. Nothing was retried."
                    return
                }
                guard let first = entries.first(where: { $0.target == target && $0.delivery.isPending }),
                      first.delivery == .waiting else { return }
                guard var record = try? self.cache.readOutgoing(first.id),
                      record.target == first.target, record.message.delivery == first.delivery else {
                    self.sessionNotice = "The next saved message could not be read. Nothing was retried."
                    return
                }
                // Keep the original payload recoverable and preserve FIFO.
                // Neither reconnect nor an explicit retry can authorize an old
                // ambiguous Idea record, and uncertain/accepted rows stay intact.
                if record.requiresIdeaReview {
                    self.sessionNotice = "A saved idea needs review. Recover or remove it before sending new messages."
                    return
                }
                guard record.canSend(to: target, explicit: record.message.id == explicit),
                      let route = self.submissionRoute(), self.stillCurrent(route),
                      route.conversation == target.conversation else { return }
                let attachments = record.attachments.compactMap(\.attachment)
                guard attachments.count == record.attachments.count else {
                    self.sessionNotice = "A pending attachment could not be restored. Nothing was sent."
                    return
                }
                let id = record.message.id
                // The irreversible network boundary is always preceded by a
                // durable uncertainty marker. App termination cannot replay it.
                record.message.delivery = .unconfirmed
                do { try self.cache.saveOutgoing(record) }
                catch {
                    self.sessionNotice = "The outgoing queue could not be updated. Nothing was sent."
                    return
                }
                self.outboxActiveID = id
                self.outgoingChanged()
                self.onUpdate?(id) { $0.delivery = .sending }
                let receipt = await self.deliver(text: record.text, attachments: attachments,
                                                 stableSubmission: id.uuidString,
                                                 strictReceipt: true, forceQueue: record.queuedOffline)
                let replayConfirmed = self.outboxConfirmedInFlight.remove(id) != nil
                self.outboxActiveID = nil
                if receipt || replayConfirmed {
                    record.message.delivery = .accepted
                    do { try self.cache.saveOutgoing(record) }
                    catch { record.message.delivery = .unconfirmed }
                }
                if self.outgoingTarget == target {
                    self.onUpdate?(id) { $0.delivery = record.message.delivery }
                    if record.message.delivery == .accepted, self.persistConversation(self.provideMessages?() ?? []) {
                        try? self.cache.removeOutgoing(id)
                    }
                }
                self.outgoingChanged()
                guard record.message.delivery == .accepted else { return }
            }
        }
    }

    /// A persisted-turn receipt proves an exact submission reached the
    /// original session. Matching text alone is never delivery evidence.
    nonisolated static func persistedSubmissionID(_ event: [String: Any], session: String) -> UUID? {
        guard event["type"] as? String == "message.complete", event["session_id"] as? String == session,
              let payload = event["payload"] as? [String: Any],
              let receipt = payload["persisted_turn"] as? [String: Any],
              let raw = receipt["submission_id"] as? String, let id = UUID(uuidString: raw),
              let row = receipt["user_row_id"] as? Int, row > 0,
              let rows = receipt["row_ids"] as? [Int], rows.contains(row) else { return nil }
        return id
    }

    private func reconcileOutgoingReceipt(_ event: [String: Any], session: String, conversation: String) {
        guard gateway.canonical, runtimeID == session, let target = outgoingTarget,
              target.conversation == conversation else { return }
        reconcilePersistedOutgoing(event, session: session, target: target)
    }

    private func reconcilePersistedOutgoing(_ event: [String: Any], session: String, target: OutgoingTarget) {
        guard let server = connection?.server, target.matchesOriginalProfile(server),
              let id = Self.persistedSubmissionID(event, session: session),
              var record = try? cache.readOutgoing(id), record.target == target,
              record.message.delivery == .unconfirmed else { return }
        if outboxActiveID == id { outboxConfirmedInFlight.insert(id); return }
        record.message.delivery = .accepted
        do { try cache.saveOutgoing(record) } catch { return }
        outgoingChanged()
        if outgoingTarget == target {
            restoreOutgoing()
            Task { @MainActor [weak self] in self?.scheduleOutboxDrain() }
        }
    }

    /// A stored host row naming an exact submission id is the same proof as
    /// a persisted-turn receipt. It recovers a receipt the replay window
    /// could not supply (truncated ring, restarted host, missed frame).
    /// Rows must come from the conversation the outgoing target names.
    func reconcileOutgoingFromHistory(_ rows: [[String: Any]], conversation: String) {
        guard let server = connection?.server, let target = outgoingTarget,
              target.conversation == conversation, target.matchesOriginalProfile(server) else { return }
        let ids = HistorySubmissionReceipts.acceptedSubmissionIDs(in: rows)
        guard !ids.isEmpty, let entries = try? cache.outgoingIndex() else { return }
        var changed = false
        for entry in entries where entry.target == target && entry.delivery == .unconfirmed && ids.contains(entry.id) {
            guard var record = try? cache.readOutgoing(entry.id), record.target == target,
                  record.message.delivery == .unconfirmed else { continue }
            if outboxActiveID == entry.id { outboxConfirmedInFlight.insert(entry.id); continue }
            record.message.delivery = .accepted
            do { try cache.saveOutgoing(record) } catch { continue }
            reliability.clear(entry.id)
            changed = true
        }
        guard changed else { return }
        outgoingChanged()
        restoreOutgoing()
        Task { @MainActor [weak self] in self?.scheduleOutboxDrain() }
    }

    /// What the phone can prove about one tracked submission.
    func submissionReceiptState(_ id: UUID) -> SubmissionReceiptState? {
        guard let target = outgoingTarget else { return nil }
        let delivery: OutgoingDelivery?
        if let record = try? cache.readOutgoing(id), record.target == target {
            delivery = outboxActiveID == id ? .sending : record.message.delivery
        } else {
            delivery = (provideMessages?() ?? []).first { $0.id == id && $0.isUser }?.delivery
        }
        let bound = (presence?.activities ?? []).filter {
            $0.conversation == target.conversation && $0.work?.submission == id.uuidString && $0.work?.execution != nil
        }
        let phase = bound.count == 1 ? bound.first?.work?.phase : nil
        return SubmissionReceiptState.project(delivery: delivery, phase: phase)
    }

    /// The conversation-scoped pre-submit failure for a pending record.
    func attachmentFailure(for id: UUID) -> ChatReliabilityCoordinator.PreSubmitFailure? {
        guard let target = outgoingTarget else { return nil }
        return reliability.failure(for: id, conversation: target.conversation)
    }

    /// One explicit retry for a record whose attachment upload failed before
    /// `prompt.submit` was attempted in this app session. Refused when the
    /// evidence is missing (for example after relaunch), belongs to another
    /// conversation, a staged picture may remain, or an earlier message of
    /// this conversation is still pending.
    @discardableResult
    func retryAfterAttachmentFailure(_ id: UUID) -> Bool {
        guard attached, connection?.state == .connected, let target = outgoingTarget,
              let failure = reliability.failure(for: id, conversation: target.conversation),
              failure.allowsExplicitRetry, outboxActiveID != id,
              let entries = try? cache.outgoingIndex(),
              entries.first(where: { $0.target == target && $0.delivery.isPending })?.id == id,
              var record = try? cache.readOutgoing(id), record.target == target,
              record.message.delivery == .unconfirmed else { return false }
        record.message.delivery = .waiting
        do { try cache.saveOutgoing(record) } catch {
            sessionNotice = "The outgoing queue could not be updated. Nothing was sent."
            return false
        }
        reliability.clear(id)
        onUpdate?(id) { $0.delivery = .waiting }
        outgoingChanged()
        scheduleOutboxDrain(explicit: id)
        return true
    }

    /// Freeze every mutable part of a send before its first suspension.
    private struct SubmissionRoute {
        let owner: HermesGateway
        let session: String
        let conversation: String
        let profile: String
        let epoch: Int
        let socket: UUID
        let server: StoredHermesServer?
        let authority: UUID?
    }

    private func submissionRoute() -> SubmissionRoute? {
        guard attached, let runtimeID else { return nil }
        return SubmissionRoute(owner: gateway, session: runtimeID, conversation: activityConversation,
                               profile: profile, epoch: attachEpoch, socket: controlSocketID,
                               server: connection?.server, authority: connection?.authenticationGeneration)
    }

    private func stillCurrent(_ route: SubmissionRoute) -> Bool {
        attached && !Task.isCancelled && gateway === route.owner && runtimeID == route.session
            && activityConversation == route.conversation && profile == route.profile
            && attachEpoch == route.epoch && controlSocketID == route.socket
            && connection?.server == route.server && connection?.authenticationGeneration == route.authority
            && (route.server == nil || connection?.state == .connected)
    }

    nonisolated static func positiveSubmissionReceipt(_ reply: [String: Any]) -> Bool {
        if let status = reply["status"] as? String {
            // Canonical authority may acknowledge an admission after its
            // worker has already started. This is not a failed send.
            if status == "started" {
                return (reply["admission_id"] as? String)?.isEmpty == false
            }
            return ["streaming", "queued", "steered", "redirected"].contains(status)
        }
        if reply["voice_stopped"] as? Bool == true { return true }
        if let admission = reply["admission_id"] as? String { return !admission.isEmpty }
        return false
    }

    /// The same send for the retry path, which has no attachment list to
    /// hand back: it starts the turn if the session is idle and otherwise
    /// steers or queues exactly as above.
    func submit(text: String) {
        guard attached, runtimeID != nil else { return }
        // Reserve the typing row in the same update as the local echo.
        // Starting one turn of the run loop later moves the bubble twice.
        Task.immediate { @MainActor in _ = await deliver(text: text, attachments: []) }
    }

    private func deliver(text: String, attachments: [ComposerAttachment], stableSubmission: String? = nil,
                         strictReceipt: Bool = false, forceQueue: Bool = false) async -> Bool {
        guard let route = submissionRoute(), stillCurrent(route) else { return false }
        let conversation = route.conversation
        let submission = route.owner.canonical ? (stableSubmission ?? UUID().uuidString) : nil
        let idle = !isStreaming && !sessionRunning
        if idle { turnPrompt = text }
        if idle {
#if DEBUG
            latency = TurnLatency()
            latency?.mark(.submitted)
#endif
            beginTurn(prompt: text, submission: submission)
            placeholderPending = true
        }
        noteSent(text)
        // A durable composer send is a normal transcript message, not a
        // live steering hint. Preserve its submission ID through the host's
        // admission queue, including when a turn is already running.
        // The separate direct steering path remains generation-fenced.
        if !strictReceipt, !idle, !forceQueue, attachments.isEmpty, route.owner.canonical, generation != nil {
            switch await steer(text: text, route: route) {
            case .admitted:
                if let id = turnActivityID { presence?.recordSteering(for: id, instruction: text) }
                return true
            case .ambiguous: return !strictReceipt
            case .refused: break
            }
        }
        guard stillCurrent(route) else { return false }
        let record = idle ? turnActivityID : submission.flatMap {
            presence?.newActivityWork(conversation: conversation, prompt: text, submission: $0, legacy: false)
        }
        let accepted = await queue(text: text, attachments: attachments, submission: submission,
                                   route: route, record: record, strictReceipt: strictReceipt)
        if strictReceipt, !accepted, idle, stillCurrent(route), placeholderPending, !sessionRunning {
            if let record { presence?.updateWork(record) { $0.reduce(.disconnected) } }
            finishTurn()
            finishRun()
        }
        return accepted
    }

    private enum SteerResult { case admitted, refused, ambiguous }

    private func steer(text: String, route: SubmissionRoute) async -> SteerResult {
        guard stillCurrent(route) else { return .ambiguous }
        var params: [String: Any] = ["session_id": route.session, "text": text]
        if route.owner.canonical {
            guard let generation else { return .ambiguous }
            params["profile"] = route.profile
            params["execution_generation"] = generation
        }
        do {
            let reply = try await route.owner.call("session.steer", params)
            switch reply["status"] as? String {
            case "redirected", "queued": return .admitted
            case "rejected":
                // Only an explicit "not delivered" is safe to send again. A
                // plain rejection can follow a delivery whose acknowledgement
                // was lost, so it is left alone rather than re-sent.
                return (reply["delivered"] as? Bool) == false ? .refused : .ambiguous
            default: return .ambiguous
            }
        } catch {
            return .ambiguous
        }
    }

    /// Stages attachments and admits the turn as the next one. On failure
    /// the staged images are detached so they cannot leak into a later turn.
    private func queue(text: String, attachments: [ComposerAttachment], submission: String?,
                       route: SubmissionRoute, record: UUID?, strictReceipt: Bool) async -> Bool {
        let scope = attachmentScope
        var refs: [String] = []
        var stagedImages: [String] = []
        // Image uploads whose outcome is not known may still be staged in
        // the host session even though no prompt was submitted.
        var unaccountedImages = 0
        do {
            for item in attachments {
                guard stillCurrent(route) else { throw CancellationError() }
                if item.kind == .image {
                    unaccountedImages += 1
                    let reply = try await route.owner.call("image.attach_bytes", [
                        "session_id": route.session, "content_base64": item.data.base64EncodedString(),
                        "filename": item.name], timeout: 60)
                    if (reply["attached"] as? Bool) == false { unaccountedImages -= 1 }
                    guard stillCurrent(route) else { throw CancellationError() }
                    guard (reply["attached"] as? Bool) != false,
                          !strictReceipt || (reply["attached"] as? Bool == true && (reply["path"] as? String)?.isEmpty == false) else {
                        throw HermesRPCError(code: -1, message: "attachment receipt unconfirmed")
                    }
                    if let path = reply["path"] as? String {
                        stagedImages.append(path)
                        unaccountedImages -= 1
                        AttachmentImages.shared.remember(item.data, for: AttachmentKey(scope: scope, identity: path))
                    }
                } else {
                    let url = "data:\(ComposerAttachment.mime(of: item.name));base64,\(item.data.base64EncodedString())"
                    let reply = try await route.owner.call("file.attach", [
                        "session_id": route.session, "data_url": url, "name": item.name], timeout: 60)
                    guard stillCurrent(route) else { throw CancellationError() }
                    guard let ref = reply["ref_text"] as? String, !ref.isEmpty,
                          !strictReceipt || reply["attached"] as? Bool == true else {
                        throw HermesRPCError(code: -1, message: "file receipt unconfirmed")
                    }
                    refs.append(ref)
                }
            }
        } catch {
            // Cleanup is safe only while the original socket/session is still
            // current and before prompt submission. Never address a new session.
            var detached = 0
            for path in stagedImages {
                guard stillCurrent(route) else { break }
                if let reply = try? await route.owner.call("image.detach", ["session_id": route.session, "path": path]),
                   stillCurrent(route), reply["detached"] as? Bool == true {
                    AttachmentImages.shared.evict(AttachmentKey(scope: scope, identity: path))
                    detached += 1
                }
            }
            if let record {
                presence?.updateWork(record) { $0.reduce(strictReceipt ? .disconnected : .ending(.failed, userRow: nil)) }
            }
            // prompt.submit was never attempted. Keep exact, conversation-scoped
            // evidence so this record can be offered one explicit retry.
            if strictReceipt, let submission, let id = UUID(uuidString: submission) {
                reliability.notePreSubmitFailure(.init(
                    id: id, conversation: route.conversation, cause: ChatReliabilityCoordinator.cause(of: error),
                    stagingClean: unaccountedImages == 0 && detached == stagedImages.count))
                if stillCurrent(route) {
                    sessionNotice = "An attachment could not be uploaded. The message was not sent."
                }
            }
            return false
        }
        guard stillCurrent(route) else { return false }
        // After attempting prompt.submit, absence of acknowledgement is not
        // proof of rejection. Do not detach images from a possibly admitted turn.
        return await sendPrompt(Self.composedText(refs: refs, text: text), submission: submission,
                                route: route, record: record, strictReceipt: strictReceipt)
    }

    private func sendPrompt(_ text: String, submission: String?, route: SubmissionRoute,
                            record: UUID?, strictReceipt: Bool) async -> Bool {
        guard stillCurrent(route) else { return false }
        presence?.armForegroundGrace()
        let conversation = route.conversation
        var params: [String: Any] = ["session_id": route.session, "text": text, "queued": true]
        if let submission {
            params["submission_id"] = submission
            params["profile"] = route.profile
        }
        do {
            let reply = try await route.owner.call("prompt.submit", params)
            let positive = !strictReceipt || Self.positiveSubmissionReceipt(reply)
            guard stillCurrent(route) else { return positive }
            guard positive else { return false }
            if let submission, let admission = reply["admission_id"] as? String {
                let active = turnActivityID
                let bound = presence?.bindWork(conversation: conversation, submission: submission, admission: admission)
                if conversation == activityConversation, let active, presence?.activity(active) == nil {
                    turnActivityID = bound
                }
                if var parked = backgroundRuns[conversation], let active = parked.activityID, presence?.activity(active) == nil {
                    parked.activityID = bound
                    backgroundRuns[conversation] = parked
                }
            } else if reply["voice_stopped"] as? Bool == true, let record {
                presence?.activities.removeAll { $0.id == record }
            }
            return true
        } catch {
            if let record, submission == nil {
                presence?.updateWork(record) { $0.reduce(.ending(.unknown, userRow: nil)) }
            }
            // A lost canonical receipt is not a rejection. Replay may bind it later.
            return false
        }
    }

    /// The host's own shape: each file's reference, a blank line, the words.
    static func composedText(refs: [String], text: String) -> String {
        ([refs.joined(separator: "\n\n")] + [text]).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func stop() {
        guard let route = submissionRoute(), stillCurrent(route) else { return }
        runOutcome = "Stopped"
        stopping = true
        refreshStatus()
        var params: [String: Any] = ["session_id": route.session]
        if route.owner.canonical {
            params["profile"] = route.profile
            if let generation { params["execution_generation"] = generation }
        }
        Task {
            guard stillCurrent(route) else { return }
            _ = try? await route.owner.call("session.interrupt", params)
        }
    }

    // MARK: - The turn

    private func beginTurn(prompt: String? = nil, submission: String? = nil) {
        let message = ChatMessage(isUser: false, text: "")
        streamingMessageID = message.id
        lastAnchorID = message.id
        streamingText = ""
        committedText = ""
        ledger = TurnLedger()
        if prompt?.isEmpty == false { ledger.markInteractive() }
        presentationToolStarts.removeAll()
        sawToolEvent = false
        resetPillEvidence()
        onAppend?(message)
        isStreaming = true
        if prompt?.isEmpty == false || !gateway.canonical { openTurnEntry(prompt: prompt ?? turnPrompt, submission: submission) }
        statusBase = .thinking
        refreshStatus()
    }

    // MARK: - Segments

    /// Commentary has a work-log identity, not a conversation bubble.
    private func seal(_ outcome: TurnLedger.Seal, beforeTool: String? = nil) {
        switch outcome {
        case .ignore:
            return
        case .remark(let text):
            if let id = ledger.remarks.last?.id { recordRemark(text, id: id, beforeTool: beforeTool) }
            clearLiveText()
        }
    }

    /// The stream began a new segment with no seal for the one before: what
    /// that one said was progress.
    private func closeCrossedSegment(_ outcome: TurnLedger.Seal) {
        if case .remark(let text) = outcome, let id = ledger.remarks.last?.id { recordRemark(text, id: id) }
        clearLiveText()
    }

    /// The streaming message holds no words any more: its typing dots show
    /// again until the next segment writes into it.
    private func clearLiveText() {
        commitTask?.cancel(); commitTask = nil
        streamingText = ""
        committedText = ""
        if let id = streamingMessageID { onUpdate?(id) { $0.text = "" } }
    }


    /// A short remark made before a round of tool calls, kept with the
    /// work it belongs to.
    private func recordRemark(_ raw: String, id: UUID, beforeTool: String? = nil) {
        guard let text = SilenceProjection.final(raw, origin: ledger.deliveryOrigin) else { return }
        if turnActivityID == nil && !gateway.canonical { openTurnEntry(prompt: turnPrompt) }
        guard let turnActivityID else { return }
        presence?.update(turnActivityID) { entry in
            guard !entry.steps.contains(where: { $0.id == id }) else { return }
            let note = ProfileStep(id: id, title: text, detail: "", state: .done, isNote: true)
            if let beforeTool, let index = entry.steps.firstIndex(where: { $0.toolID == beforeTool }) {
                entry.steps.insert(note, at: index)
            } else { entry.steps.append(note) }
        }
        presence?.semanticEvidenceChanged(turnActivityID)
    }

    private func retractRemark(_ id: UUID) {
        guard let turnActivityID else { return }
        presence?.update(turnActivityID) { entry in
            entry.steps.removeAll { $0.isNote == true && $0.id == id }
        }
    }

    /// Ends the message side of a turn: the final text lands
    /// and the placeholder bookkeeping clears. The run
    /// itself — the live label, and the log entry if the
    /// work earned one — ends only when the host says the
    /// session stopped (finishRun), so the header never
    /// drops the working state between the messages of one
    /// piece of work.
    private func finishTurn() {
        commitTask?.cancel()
        commitTask = nil
        if let streamingMessageID {
            // The host's text can carry blank lines at its edges; a short
            // reply should hug its words. What the turn already showed (a
            // settled segment) is not painted a second time, and a segment
            // that produced no words at all must not leave an empty card.
            // A disconnected or superseded unclassified stream has no
            // delivery verdict yet. Let the persisted transcript recover it.
            let resolved: TurnLedger.Final
            if pendingEnding == nil, ledger.deliveryOrigin != .interactive {
                resolved = .nothing
            } else {
                resolved = ledger.resolve(final: pendingEnding?.text ?? "", live: streamingText,
                                          redelivered: pendingEnding?.redelivered == true)
            }
            switch resolved {
            case .show(let text), .promote(let text):
                // The host said this reply is words it already delivered: the progress
                // note that held them moves back here, so they appear once.
                if let id = ledger.promotedRemarkID { retractRemark(id) }
                let rowID = pendingEnding?.rowID
#if DEBUG
                if !text.isEmpty { latency?.markOnce(.firstVisible) }
#endif
                onUpdate?(streamingMessageID) { row in
                    row.text = text
                    if let rowID { row.serverID = rowID }
                }
                // Notify only for a newly delivered, nonempty final reply.
                if let ending = pendingEnding, !ending.redelivered,
                   ["complete", "completed", "success"].contains(ending.status.lowercased()),
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    CocoNotificationSettings.completedReply(streamingMessageID)
                }
            case .nothing:
                onRemove?(streamingMessageID)
            }
        }
        if let status = pendingEnding?.status.lowercased() {
            if status == "error" || status == "failed" { runOutcome = runOutcome ?? "Failed" }
            if status == "interrupted" || status == "cancelled" || status == "canceled" { runOutcome = runOutcome ?? "Stopped" }
        }
        // The turn failed and said nothing: its closing line, the one the host
        // stores for it, goes in after whatever the reply had already shown.
        if let failure = pendingFailure { appendFailureNotice(cause: failure.cause) }
        pendingFailure = nil
        streamingMessageID = nil
        placeholderPending = false
        pendingEnding = nil
        streamingText = ""
        committedText = ""
        isStreaming = false
#if DEBUG
        if let latency {
            // Content-free: phase names and durations only.
            NarrationDiag.log(latency.line)
            self.latency = nil
        }
#endif
    }

    /// The line a failed turn leaves in the conversation: what the host stores
    /// for it, so a reload changes nothing on screen. Retry only where the prompt
    /// can be sent again without repeating work that already ran.
    private func appendFailureNotice(cause: String?) {
        let entry = turnActivityID.flatMap { presence?.activity($0) }
        let safety = ChatNotice.retrySafety(sawToolEvent: sawToolEvent,
                                           hasActivityRecord: entry != nil,
                                           hasNonNoteStep: entry?.steps.contains { $0.isNote != true } ?? false)
        let workRan = safety != .safe
        let headline = ChatNotice.boundaryCopy(workRan: workRan)
        var line = ChatMessage(isUser: false, text: headline)
        let prompt = provideMessages?().last(where: \.isUser)
        line.notice = ChatNotice(kind: .failedTurn,
                                 retry: safety == .safe ? prompt.flatMap { HostRow.retryText(for: $0) } : nil,
                                 detail: ChatNotice.cleanedDetail(cause, avoiding: headline))
        onAppend?(line)
    }

    /// The text the screen holds for the streaming reply, and the
    /// pending commit that brings it up to date. Tokens land in
    /// `streamingText` as they arrive; the message is rewritten at most
    /// every 50 ms after the brief initial lookahead, so a long reply is parsed
    /// and laid out 20 times a second, not once per token.
    private var presentationToolStarts: Set<String> = []
    private var committedText = ""
    private var commitTask: Task<Void, Never>?
    private var lastCommit = Date.distantPast
    static let commitInterval: TimeInterval = 0.05
    // The host may not label interim text until a tool/segment boundary.
    // Briefly hold the opening chunk; known interim text never reaches the
    // bubble during this window. Long unlabeled commentary still requires
    // an early host marker to distinguish it from a genuine live answer.
    static let initialSegmentLookahead: TimeInterval = 0.3

    private func scheduleCommit() {
        guard commitTask == nil else { return }
        let wait = committedText.isEmpty ? Self.initialSegmentLookahead
            : Self.commitInterval - Date().timeIntervalSince(lastCommit)
        if wait <= 0 { commitStreamingText(); return }
        commitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.commitTask = nil
            self?.commitStreamingText()
        }
    }

    private func commitStreamingText() {
        guard let id = streamingMessageID else { return }
        let text = ledger.preview(streamingText)
        guard committedText != text else { return }
#if DEBUG
        if !text.isEmpty { latency?.markOnce(.firstVisible) }
#endif
        committedText = text
        lastCommit = Date()
        onUpdate?(id) { $0.text = text }
        streamPulse?.bump()
    }

    /// Ends the run: the turn's entry in the record is
    /// closed with what came of it, and the live step clears,
    /// so the presence settles back to idle.
    /// The avatar goes idle only after a quiet moment; whatever is true
    /// then (children still running, or a new turn) decides the line.
    private func scheduleIdle() {
        runEndTask?.cancel()
        runEndTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.runEndGrace))
            guard !Task.isCancelled, let self else { return }
            self.runEndTask = nil
            self.holdTask?.cancel(); self.holdTask = nil
            self.hold = StatusHold()
            let line = self.currentStatusLine()
            if let line { self.hold.release(line, monotonicNow: .now) }
            self.presence?.liveStep = line
        }
    }

    private func finishRun(settle: Bool = false) {
        runEndTask?.cancel(); runEndTask = nil
        let detached = detachInterrupted
        detachInterrupted = false
        let lastLine = presence?.liveStep
        if let turnActivityID, runOutcome == "Connection dropped" || runOutcome == "Interrupted" {
            if runOutcome == "Interrupted", !gateway.canonical {
                // A legacy run is tied to this client connection. A canonical
                // execution persists at the host, so losing observation isn't an interruption verdict.
                presence?.updateWork(turnActivityID) { work in
                    if work.phase.open { work.reduce(.ending(.interrupted, userRow: nil)) }
                    // Leaving mid-run is this client ending the watching,
                    // not the host stopping the turn.
                    if detached { work.endNote = "Interrupted" }
                }
            } else if runOutcome == "Connection dropped" {
                // The work's fate is unknown; the entry says why the
                // watching ended rather than claiming an outcome for it.
                presence?.updateWork(turnActivityID) { work in
                    work.endNote = "Connection dropped"
                    work.reduce(.disconnected)
                }
            } else { closeActivity(turnActivityID) }
        }
        turnActivityID = nil
        resetNarration()
        turnStartedAt = nil
        runOutcome = nil
        turnPrompt = ""
        toolsInFlight.removeAll()
        liveTools.removeAll()
        resetPillEvidence()
        statusBase = .none
        stopping = false
        // Children outlive the turn: they keep the line until they finish.
        holdTask?.cancel(); holdTask = nil
        hold = StatusHold()
        let remaining = currentStatusLine()
        if let remaining { hold.release(remaining, monotonicNow: .now) }
        if remaining == nil, settle, let lastLine, lastLine != LiveStatus.collectingThoughts {
            // Not idle yet: the host may start the next turn of this work.
            presence?.liveStep = lastLine
            scheduleIdle()
        } else {
            presence?.liveStep = remaining
        }
    }


    /// The chat pill owns its held live label. Activity rows project their
    /// own current operation directly from the execution record.
    private func setLiveLabel(_ label: String?) {
        switch hold.offer(label, monotonicNow: .now) {
        case .unchanged:
            holdTask?.cancel(); holdTask = nil
            applyLiveLabel(label)
        case .show:
            holdTask?.cancel(); holdTask = nil
            applyLiveLabel(label)
        case .wait(let seconds):
            // Only the latest waiting line survives the wait.
            holdTask?.cancel()
            holdTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled, let self else { return }
                self.holdTask = nil
                // Recomputed now, so a line that stopped being true never lands.
                let current = self.currentStatusLine()
                guard let current else { self.setLiveLabel(nil); return }
                self.hold.release(current, monotonicNow: .now)
                self.applyLiveLabel(current)
            }
        }
    }

    private func applyLiveLabel(_ label: String?) {
        if presence?.liveStep != label { presence?.liveStep = label }
    }

    /// Internal, not private, so the chat-level tests can assert the
    /// DISPLAYED line itself (approval precedence over an active plan
    /// phase) rather than only the record state behind it.
    func currentStatusLine(assumeActive: Bool = false) -> String? {
        let active = assumeActive || isStreaming || turnActivityID != nil || attachedRunning
        let work = active ? turnActivityID.flatMap { presence?.activity($0)?.work } : nil
        let running = work.map { $0.phase == .running || $0.phase == .submitted } ?? false
        // The agent's own phase (plugin contract 2), only while its work runs.
        let phase = notePhase(running ? work?.hostPhase : nil)
        // Canonical plans must pass the work record's ownership and ordering
        // checks before influencing the pill, even when it has no active item.
        let legacyObjective = active && work == nil && !gateway.canonical ? taskLine : nil
        // Stock plan words ("Reviewing tests") may fill a pause, never name a
        // running operation, and never stand in for the agent's own phase.
        let objective: String? = {
            guard phase == nil else { return nil }
            if work?.hostPhase != nil { return running ? LiveStatus.objective(work?.currentPhase) : nil }
            return LiveStatus.objective(work?.livePhase ?? legacyObjective)
        }()
        var source = "base"
        let line: String?
        if waitingOnYou {
            line = "Waiting for your answer"; source = "waiting"
        } else if stopping {
            line = "Stopping"; source = "stopping"
        } else if statusBase == .compacting || (manualCompaction?.target == controlTarget && manualCompaction != nil) {
            line = LiveStatus.collectingThoughts; source = "compacting"
        } else if let newest = batchTool() {
            let operation = operationLine(for: newest, work: work)
            // The agent's own line stands until it writes the next one, as in
            // the reference: calls inside a phase are how it does that work.
            // Only a phase left unrefreshed for `phaseStale` gives way to a
            // later, clearly named call.
            if let phase, !(operation.specific && startedAfterPhase(newest.id)) {
                line = phase; source = "agent-phase"
            } else {
                line = operation.text; source = operation.specific ? "operation" : "operation-fallback"
            }
        } else if running, let text = openRecordedCallLine(work) {
            // A call the record knows is open (restored from the host's event
            // replay) while no live tool event has arrived yet.
            line = phase ?? text; source = phase == nil ? "work-record" : "agent-phase"
        } else if active, statusBase == .writing {
            line = LiveStatus.responding; source = "writing"
        } else if let phase {
            line = phase; source = "agent-phase"
        } else {
            let held = heldOperationLine()
            line = LiveStatus.line(tools: [], subagents: delegation.tasks.filter { $0.state.isLive }.count,
                                   base: statusBase, stopping: false, turnActive: active,
                                   summary: objective ?? held, background: Self.backgroundLine(backgroundProcesses))
            source = objective != nil ? "objective" : held != nil ? "held-operation" : "base"
        }
        #if DEBUG
        if let line, "\(source): \(line)" != lastProvenance {
            lastProvenance = "\(source): \(line)"
            NarrationDiag.log("shown [\(source)] \(line)")
        }
        #else
        _ = source
        #endif
        return line
    }

    /// The running call as the pill says it: the shared phrase when it names
    /// the call; otherwise the on-device narration or the record's specific
    /// title, then the phrase's own plain fallback. Never a stock objective.
    private func operationLine(for tool: LiveTool, work: ActivityWork?) -> LiveStatus.PillOperation {
        let operation = LiveStatus.pillOperation(for: tool) ?? LiveStatus.PillOperation(text: "Working", specific: false)
        if operation.specific { return operation }
        let recorded = work?.calls.first { $0.id == tool.id && $0.started && $0.result == nil }
        if let narrated = LiveStatus.pillAccept(recorded?.narrated) { return LiveStatus.PillOperation(text: narrated, specific: true) }
        if recorded?.specific == true, let title = LiveStatus.pillAccept(recorded?.title) {
            return LiveStatus.PillOperation(text: title, specific: true)
        }
        return operation
    }

    private func openRecordedCallLine(_ work: ActivityWork?) -> String? {
        guard let call = work?.calls.last(where: {
            $0.started && $0.result == nil && $0.planning != true && $0.housekeeping != true
                && !($0.title.lowercased().contains("declare") && $0.title.lowercased().contains("intent"))
        }) else { return nil }
        return LiveStatus.pillAccept(call.narrated) ?? LiveStatus.pillAccept(call.title)
    }

    /// Records when the agent's phase changed, so a later call can be told
    /// apart from the batch the phase was declared with.
    private func notePhase(_ raw: String?) -> String? {
        let phase = LiveStatus.pillPhase(raw)
        if phase != trackedPhase {
            trackedPhase = phase
            phaseChangedAt = phase == nil ? nil : .now
        }
        return phase
    }

    private func startedAfterPhase(_ toolID: String) -> Bool {
        guard let started = toolStartedAt[toolID], let changed = phaseChangedAt else { return false }
        let d = changed.duration(to: started)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 > phaseStaleAfter
    }

    /// The call that names the line. Calls the agent issued together are one
    /// piece of work and get one line, not a flash each: the first that did
    /// real work stands while its batch runs. When it has finished and a
    /// sibling is still going, the sibling takes over.
    private func batchTool() -> LiveTool? {
        let open = liveTools.filter { !LiveStatus.isHiddenTool($0) }
        if let id = batchLeadID, let lead = open.first(where: { $0.id == id }) { return lead }
        return open.last
    }

    /// Called as a call starts. It joins the running batch when it began
    /// within `batchWindow` of the batch's first call and that work is still
    /// open; otherwise it is newer work and leads its own.
    private func noteStartedCall(_ tool: LiveTool) {
        let now = ContinuousClock.now
        if let lead = batchLeadID.flatMap({ id in liveTools.first { $0.id == id } }), let began = batchBegan, lead.id != tool.id,
           began.duration(to: now) < .seconds(Self.batchWindow) {
            // Bookkeeping, or a call nothing can name, never keeps the line
            // from one that says what the batch is for.
            let weak = LiveStatus.isBookkeeping(lead) || LiveStatus.pillOperation(for: lead)?.specific != true
            if weak, !LiveStatus.isBookkeeping(tool), LiveStatus.pillOperation(for: tool)?.specific == true { batchLeadID = tool.id }
            return
        }
        batchLeadID = tool.id
        batchBegan = now
    }

    /// The line of the call that just finished, through the pause after it.
    private func heldOperationLine() -> String? {
        guard statusBase == .thinking, let line = gapLine, let since = gapLineSince,
              !liveTools.contains(where: { !LiveStatus.isHiddenTool($0) }) else { return nil }
        let d = since.duration(to: .now)
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 < Self.operationHold ? line : nil
    }

    /// A call finished: its line stands until the next call, the reply, or
    /// `operationHold`. Calls that ran together are one batch: the pause keeps
    /// the last of them that did real work, not bookkeeping (a skill load, a
    /// plan update) that happened to end last.
    private func noteFinishedCall(_ tool: LiveTool?, batchDone: Bool) {
        guard let tool else { return }
        let line = LiveStatus.pillOperation(for: tool)?.text
        // The pause keeps the line the batch showed, so ending adds no change.
        if let line, batchLine == nil || (!LiveStatus.isBookkeeping(tool) && (tool.id == batchLeadID || !batchLineIsLead)) {
            batchLine = line
            batchLineIsLead = tool.id == batchLeadID
        }
        guard batchDone else { return }
        gapTask?.cancel(); gapTask = nil
        guard let line = batchLine else {
            gapLine = nil; gapLineSince = nil
            return
        }
        batchLine = nil
        gapLine = line
        gapLineSince = .now
        gapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.operationHold + 0.05))
            guard !Task.isCancelled, let self else { return }
            self.gapTask = nil
            self.refreshStatus()
        }
    }

    /// A `running: false` arrived while the turn ran. The host is the
    /// authority, but this has only ever been seen before message.start, so
    /// it is confirmed: any frame of the turn cancels this (see handleEvent);
    /// silence for `endConfirmGrace` ends the run as the frame said.
    private func armEndCheck() {
        endCheckTask?.cancel()
        endCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.endConfirmGrace))
            guard !Task.isCancelled, let self else { return }
            self.endCheckTask = nil
            guard self.turnActivityID != nil || self.isStreaming || self.presence?.liveStep != nil else { return }
            self.sessionRunning = false
            if self.isStreaming { self.finishTurn() }
            self.finishRun(settle: false)
        }
    }

    /// Nothing of one turn's or one chat's pill evidence reaches another.
    private func resetPillEvidence() {
        toolStartedAt.removeAll()
        trackedPhase = nil; phaseChangedAt = nil
        gapTask?.cancel(); gapTask = nil
        gapLine = nil; gapLineSince = nil
        batchLine = nil; batchLeadID = nil; batchBegan = nil
        endCheckTask?.cancel(); endCheckTask = nil
    }

    /// Nothing about the last turn's purpose survives into the next, or into
    /// another conversation.
    private func resetNarration() {
        taskLine = nil; taskGoal = nil
    }

    /// The one place the status line is decided.
    private func refreshStatus() { publishRunningElsewhere(); setLiveLabel(currentStatusLine()) }

    /// Opens the record entry for a turn the moment it
    /// starts, titled by what was asked. A turn that starts
    /// using tools becomes a task with steps.
    private var activityConversation: String { shownID ?? runtimeID ?? "unattached" }

    private func openTurnEntry(prompt: String, submission: String? = nil) {
        guard turnActivityID == nil else { return }
        turnStartedAt = Date()
        runOutcome = nil
        let workID = presence?.newActivityWork(conversation: activityConversation, prompt: prompt,
                                               submission: submission, legacy: !gateway.canonical && prompt.isEmpty)
        turnActivityID = workID
        if let workID, let intent = presence?.activity(workID)?.work?.intent {
            startWorkNarration(workID: workID, intent: intent)
        }
    }

    private func startWorkNarration(workID: UUID, intent: String) {
        // The installed store engine owns titles and retrospective copy.
        // Keep the standalone writer for headless clients and existing fixtures.
        if let presence, ActivityNarrationRuntime.engine(for: presence) != nil { return }
        guard !intent.isEmpty else { return }
        let key = "title:\(workID.uuidString)"
        guard narrationInFlight.insert(key).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.narrationInFlight.remove(key) }
            let title = await WorkNarration.write(
                .init(purpose: .title, intent: intent, operation: nil, kind: nil),
                using: self.workNarration)
            guard let title, let current = self.presence?.activity(workID)?.work,
                  current.intent == intent, current.narratedTitle == nil else {
                return
            }
            self.presence?.updateWork(workID) { $0.narratedTitle = title }
            self.refreshStatus()
        }
    }

    private func startOperationNarration(workID: UUID, callID: String, operation: ActivityWork.Operation) {
        guard !operation.specific, !operation.planning, !operation.housekeeping else { return }
        let key = "operation:\(workID.uuidString):\(callID)"
        // Narration needs the operation's own evidence. Without an object
        // extracted from its arguments there is nothing to ground a phrase
        // in, and the deterministic label stands — a wait is "Waiting" or
        // "Running a command", never a restatement of the overall task.
        guard !operation.evidence.isEmpty else { return }
        guard narrationInFlight.filter({ $0.hasPrefix("operation:") }).count < 2 else { return }
        guard narrationInFlight.insert(key).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.narrationInFlight.remove(key) }
            guard let work = self.presence?.activity(workID)?.work,
                  let call = work.calls.first(where: { $0.id == callID }),
                  call.result == nil, call.specific == false, call.narrated == nil,
                  call.planning != true, call.housekeeping != true, call.started, work.phase == .running || work.phase == .submitted,
                  let intent = work.intent else { return }
            let context = work.orderedCalls.prefix { $0.id != callID }.map(\.title)
            let phrase = await WorkNarration.write(
                .init(purpose: .operation, intent: intent,
                      operation: operation.label, kind: operation.kind.rawValue,
                      context: Array(context.suffix(3)), evidence: operation.evidence),
                using: self.workNarration)
            guard let phrase else { return }
            guard let current = self.presence?.activity(workID)?.work,
                  let index = current.calls.firstIndex(where: { $0.id == callID }),
                  current.phase == .running || current.phase == .submitted,
                  current.execution == work.execution,
                  current.intent == work.intent, current.calls[index] == call,
                  current.calls[index].result == nil else {
                return
            }
            self.presence?.updateWork(workID) { $0.calls[index].narrated = phrase }
            self.refreshStatus()
        }
    }

    /// After a call finishes, the writer may retitle its step in past
    /// tense, grounded in the operation's own evidence plus its
    /// confirmed outcome — the retrospective form. It runs only for
    /// calls whose deterministic label was generic and which carry
    /// evidence of their own; the deterministic past-tense form (or
    /// the working label) stands whenever the writer returns nothing
    /// that agrees with the recorded outcome.
    private func narrateCompletedCallIfNeeded(_ workID: UUID, callID: String) {
        if let presence, ActivityNarrationRuntime.engine(for: presence) != nil { return }
        guard let work = presence?.activity(workID)?.work,
              let call = work.calls.first(where: { $0.id == callID }),
              let result = call.result, result.verdict != .unknown,
              !call.specific, call.narrated == nil, !call.evidence.isEmpty,
              let intent = work.intent else { return }
        let outcome: String
        switch result.verdict {
        case .succeeded:
            outcome = result.returnedMatches.map { "succeeded, \($0) matches returned" } ?? "succeeded"
        case .failed:
            outcome = result.exitCode.map { "failed, exit code \($0)" } ?? "failed"
        case .unknown:
            return
        }
        let operation = ActivityWork.Operation(kind: call.operationKind ?? .other,
                                               label: call.title, specific: call.specific,
                                               evidence: call.evidence)
        let key = "retro:\(workID.uuidString):\(callID)"
        guard narrationInFlight.insert(key).inserted else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.narrationInFlight.remove(key) }
            let context = work.orderedCalls.prefix { $0.id != callID }.map(\.title)
            let phrase = await WorkNarration.write(
                .init(purpose: .operation, intent: intent,
                      operation: operation.label, kind: operation.kind.rawValue,
                      context: Array(context.suffix(3)), evidence: operation.evidence,
                      outcome: outcome, retrospective: true),
                using: self.workNarration)
            guard let phrase else { return }
            guard let current = self.presence?.activity(workID)?.work,
                  let index = current.calls.firstIndex(where: { $0.id == callID }),
                  current.calls[index].result == result,
                  current.calls[index].narrated == nil else { return }
            self.presence?.updateWork(workID) { $0.calls[index].narrated = phrase }
            self.refreshStatus()
        }
    }

    /// Narration follows the record, not the screen: a turn that started on
    /// the host, was adopted on attach, or is running parked gets the same
    /// title and step narration as one submitted here. Late or repeated
    /// triggers are harmless — each request re-reads the record and lands
    /// only on the exact intent or call it was started for.
    private func narrateWorkIfNeeded(_ workID: UUID) {
        guard let work = presence?.activity(workID)?.work else { return }
        if let intent = work.intent, work.narratedTitle == nil {
            startWorkNarration(workID: workID, intent: intent)
        }
        for call in work.calls where call.started && call.result == nil && !call.specific && call.narrated == nil {
            guard let kind = call.operationKind else { continue }
            startOperationNarration(workID: workID, callID: call.id,
                                    operation: .init(kind: kind, label: call.title,
                                                     specific: call.specific, evidence: call.evidence,
                                                     planning: call.planning == true, housekeeping: call.housekeeping == true))
        }
    }

    private func narrateOpenWork(in conversation: String) {
        for entry in presence?.activities ?? [] where entry.conversation == conversation && entry.work?.phase.open == true {
            narrateWorkIfNeeded(entry.id)
        }
    }

    /// Tool names arrive as raw identifiers
    /// ("mcp__icloud__search_mail"); the live label is
    /// human: a short present-tense word.
    static func humanLabel(forTool name: String) -> String {
        var text = name.lowercased()
        if let range = text.range(of: "mcp__") {
            text = String(text[range.upperBound...])
        }
        let flat = text.split(separator: "_").joined(separator: " ")
        if flat.contains("search") { return "Searching" }
        if flat.contains("read") || flat.contains("list") || flat.contains("get") { return "Reading" }
        if flat.contains("write") || flat.contains("edit") || flat.contains("create") || flat.contains("send") { return "Writing" }
        if flat.contains("exec") || flat.contains("run") || flat.contains("command") || flat.contains("shell") { return "Running a command" }
        if flat.contains("browse") || flat.contains("fetch") || flat.contains("http") { return "Looking it up" }
        return "Working"
    }

    /// The live label for a tool step, with its object when
    /// the arguments carry one: "Reading notes.md",
    /// "Searching mail from Sam", "Running ls -la". A bare
    /// verb reads as a status; the object says what the
    /// work is actually on.
    /// A tool call as the status line reads it: the host's own label and
    /// preview when it sent them, the arguments otherwise.
    static func liveTool(id: String, name: String, payload: [String: Any]) -> LiveTool {
        let args = liveArgs(payload["args"] as? [String: Any] ?? [:])
        var hostLabel: String?
        if let first = (payload["labels"] as? [[String: Any]])?.first {
            let app = (first["app"] as? String) ?? ""
            let action = (first["action"] as? String) ?? ""
            hostLabel = action.isEmpty ? app : (app.isEmpty ? action : "\(app) · \(action)")
        }
        return LiveTool(id: id, name: name, args: args,
                        context: (payload["context"] as? String) ?? (payload["preview"] as? String),
                        hostLabel: hostLabel)
    }

    static func liveLabel(forTool name: String, args: [String: Any]?) -> String {
        let verb = humanLabel(forTool: name)
        guard let args else { return verb }
        // A command's text never appears here: a status
        // line reads "Running a command", and the raw
        // command lives in the log step's detail, where
        // raw detail belongs.
        if (args["command"] as? String)?.isEmpty == false {
            return "Running a command"
        }
        var object: String?
        if let path = (args["path"] as? String) ?? (args["file"] as? String) {
            object = (path as NSString).lastPathComponent
        } else if let query = (args["query"] as? String) ?? (args["pattern"] as? String) ?? (args["q"] as? String) {
            object = query
        } else if let url = args["url"] as? String, let host = URLComponents(string: url)?.host {
            object = host
        }
        guard let object, !object.isEmpty, verb != "Working" else { return verb }
        let label = verb + " " + String(object.prefix(24))
        return label.count <= 34 ? label : verb
    }

    private func handleSocketClose() {
        controlSocketID = UUID()
        cancelRecentTranscript()
        modelCatalog = nil
        subscription = nil
        pendingDetach = nil
        let wasAttached = attached
        attached = false
        delegation.connectionLost()
        if let conversation = shownID { presence?.disconnectActivityDependents(in: conversation) }
        liveTools.removeAll(); toolsInFlight.removeAll(); stopping = false
        if turnActivityID != nil && runOutcome == nil { runOutcome = "Connection dropped" }
        if isStreaming { finishTurn() }
        finishRun()
        forgetProcesses()
        runtimeID = nil
        connectionOffer = nil
        guard wasAttached, !recovering, let connection, connection.state == .connected else { return }
        recovering = true
        let epoch = attachEpoch
        attachTask = Task { @MainActor [weak self] in
            await self?.attachWithRecovery()
            if self?.attachEpoch == epoch {
                self?.recovering = false
                self?.attachTask = nil
            }
        }
    }

    /// The host reports a finished background process in this frame's
    /// structured kind, so the process roster refreshes and the entry
    /// shows the exit. Only the host's own kind, never the text.
    private func completionProcessRefresh(_ payload: [String: Any]) -> Bool {
        payload["display_kind"] as? String == DelegationCompletion.processKind
    }

    #if DEBUG
    private func compactionTraceContext(_ event: [String: Any]) -> String {
        func match(_ value: Any?) -> String {
            guard let id = value as? String else { return "absent" }
            if id == runtimeID { return "runtime" }
            if id == storedKey { return "stored" }
            return "other"
        }
        let payload = event["payload"] as? [String: Any] ?? [:]
        let scope = match(event["session_id"])
        let payloadScope = match(payload["session_id"])
        let payloadStoredScope = match(payload["stored_session_id"])
        let local = manualCompaction != nil
        let showing = presence?.liveStep == LiveStatus.collectingThoughts
        let paper = presence?.videoResource == LiveStatus.paperOrbit
        return "scope=\(scope) payloadScope=\(payloadScope) payloadStoredScope=\(payloadStoredScope) attached=\(attached) detaching=\(pendingDetach != nil) runtimeKnown=\(runtimeID != nil) base=\(statusBase) running=\(sessionRunning) streaming=\(isStreaming) local=\(local) label=\(showing) paper=\(paper)"
    }
    #endif

    func handleEvent(_ event: [String: Any]) {
        #if DEBUG
        let traceCompaction = CompactionTrace.shouldRecord(event) || statusBase == .compacting || manualCompaction != nil
        if traceCompaction { CompactionTrace.record("before", event, context: compactionTraceContext(event)) }
        defer {
            if traceCompaction { CompactionTrace.record("after", event, context: compactionTraceContext(event)) }
        }
        #endif
        guard pendingDetach == nil else { return }
#if DEBUG
        latency?.markOnce(.firstEvent)
#endif
        guard let type = event["type"] as? String else { return }
        #if DEBUG
        DebugSubagentRecorder.record(event)
        #endif
        // Stored-session notifications may describe a persisted transcript
        // without being entitled to mutate the attached runtime. They can
        // only trigger a read of our own current scope.
        if type == "session.updated" {
            let data = event["payload"] as? [String: Any] ?? [:]
            let scope = event["session_id"] as? String ?? data["stored_session_id"] as? String ?? data["session_id"] as? String
            let eventProfile = data["profile"] as? String
            if let scope, (scope == runtimeID || scope == storedKey),
               eventProfile == nil || eventProfile == profile { requestRecentTranscript() }
        }
        if let session = event["session_id"] as? String, session != runtimeID && type != "session.title" { return }
        if type == "message.complete", let runtimeID {
            reconcileOutgoingReceipt(event, session: runtimeID, conversation: activityConversation)
        }
        // The turn's phase before this frame is reduced into the record: a
        // `running: false` must be judged against what was true before it.
        let runningBeforeFrame: Bool = {
            guard type == "session.info", let id = turnActivityID, let phase = presence?.activity(id)?.work?.phase else { return false }
            return phase == .running || phase == .submitted
        }()
        // Any frame of the turn's own work proves it alive.
        if endCheckTask != nil, !["session.info", "session.updated", "session.usage", "sessions.changed", "platforms.changed"].contains(type) {
            endCheckTask?.cancel(); endCheckTask = nil
        }
        let activity = presence?.applyActivity(event, conversation: activityConversation, session: runtimeID,
                                               canonical: gateway.canonical, preferred: turnActivityID)
        if let activity {
            let current = turnActivityID.flatMap { presence?.activity($0)?.work }
            let incoming = presence?.activity(activity)?.work
            if let currentExecution = current?.execution, let incomingExecution = incoming?.execution,
               currentExecution.authority == incomingExecution.authority,
               incomingExecution.generation < currentExecution.generation { return }
            if ["message.start", "tool.start"].contains(type) || (turnActivityID != nil && current == nil) {
                if turnActivityID != activity { turnStartedAt = Date() }
                turnActivityID = activity
            }
        }
        if ActivityWork.isHostIntentEvent(type) {
            if runEndTask != nil { runEndTask?.cancel(); runEndTask = nil }
            refreshStatus()
            return
        }
        if type == "message.start", let activity { narrateWorkIfNeeded(activity) }
        if type == "tool.complete", let activity,
           let callID = ActivityWork.callID(event["payload"] as? [String: Any] ?? [:]) {
            narrateCompletedCallIfNeeded(activity, callID: callID)
        }
        if type.hasPrefix("subagent.") {
            let anchor = streamingMessageID ?? lastAnchorID
            delegation.apply(type, payload: event["payload"] as? [String: Any] ?? [:],
                             anchor: anchor, activity: turnActivityID)
            refreshStatus()
            return
        }
        // A broadcast: the envelope names no session, the
        // payload does. The host dropped these approvals
        // (an interrupt, a reap); the wait ended as a deny
        // nobody chose, so the cards close as withdrawn.
        if type == "approval.cancelled" {
            let payload = event["payload"] as? [String: Any] ?? [:]
            let ours = (payload["session_id"] as? String) == runtimeID
                || (payload["stored_session_id"] as? String).map { $0 == storedKey } == true
            if ours, let ids = payload["request_ids"] as? [String] { withdrawApprovals(requestIDs: ids) }
            return
        }
        if let session = event["session_id"] as? String, let runtimeID, session != runtimeID {
            if type != "session.title" { return }
        }
        let payload = event["payload"] as? [String: Any] ?? [:]
        if type == "tool.start", let activity, let id = ActivityWork.callID(payload) {
            let operation = ActivityWork.operation(name: payload["name"] as? String ?? "",
                                                   args: payload["args"] as? [String: Any])
            startOperationNarration(workID: activity, callID: id, operation: operation)
        }
        if runEndTask != nil,
           ["message.start", "message.delta", "reasoning.delta", "tool.start", "tool.generating", "tool.progress"].contains(type)
            || type.hasPrefix("subagent.") {
            runEndTask?.cancel(); runEndTask = nil
        }
        switch type {
        case "status.update":
            // Only a scoped, typed host signal can start the paper orbit.
            guard runtimeID == nil || event["session_id"] as? String == runtimeID else { return }
            if statusBase.applyCompactionStatus(payload) { refreshStatus() }
        case "message.start":
            // A start for the turn already running is a replay of it.
            if isStreaming, ledger.isReplayedStart(payload) { return }
            // The host opens a turn for a finished background delegation
            // or process and names it in the frame. That notice lives
            // in the Activity entry it completed — never as a chat
            // bubble — and the turn itself is that task's continuation
            // by ownership, so there is nothing to announce here.
            if completionProcessRefresh(payload) {
                Task { @MainActor [weak self] in await self?.refreshProcesses() }
            }
            if placeholderPending {
                placeholderPending = false
                ledger = TurnLedger()
                ledger.markInteractive()
            } else {
                if isStreaming { finishTurn() }
                beginTurn(prompt: turnActivityID == nil ? "" : nil)
            }
            ledger.begin(payload)
            if let runtimeID, event["session_id"] as? String == runtimeID { requestRecentTranscript(retryIfUnchanged: true) }
        case "reasoning.delta":
            // Private reasoning never reaches the transcript, a log or a
            // stored record. Only a transient statement of intent is
            // derived from it, for this record's own narration.
            if let text = payload["text"] as? String { presence?.noteReasoning(text, record: turnActivityID) }
            if statusBase.endCompaction() || (isStreaming && toolsInFlight.isEmpty) {
                statusBase = .thinking; refreshStatus()
            }
        case "message.delta":
            dropAdoptedTools()
            guard let text = payload["text"] as? String, !text.isEmpty,
                  let admitted = ledger.admit(delta: payload, text: text) else { return }
            // The stream moved on to a new segment without sealing the last:
            // what that one said was progress, and the bubble starts clean.
            if admitted.crossed { closeCrossedSegment(admitted.closed) }
            streamingText += admitted.text
            // Words of the reply supersede the pause line of the last call.
            if gapLine != nil { gapTask?.cancel(); gapTask = nil; gapLine = nil; gapLineSince = nil }
            // The installed wire does not mark a delta as answer or draft; the
            // tool call, the seal or the end of the turn does. Until one of them
            // says, the opening words are held (see commitStreamingText).
            if statusBase.endCompaction() || (toolsInFlight.isEmpty && statusBase != .writing) {
                statusBase = .writing; refreshStatus()
            }
            scheduleCommit()
        case "tool.generating":
            // The model has begun writing a tool call, so what it said in this
            // segment so far was a remark about the work, not the answer.
            seal(ledger.sealImplied(live: streamingText))
        case "message.interim":
            // The host closes a segment of the reply (the words said before
            // a round of tool calls). It is settled in place, or, when it is
            // only a progress remark, moved into Activity.
            let sealed = ledger.seal(payload, live: streamingText, hostText: payload["text"] as? String,
                                     alreadyStreamed: payload["already_streamed"] as? Bool == true)
            seal(sealed)
        case "tool.start":
            guard let name = payload["name"] as? String, let toolID = ActivityWork.callID(payload) else { return }
            if name == "declare_work_intent" || name.hasSuffix(":declare_work_intent") {
                refreshStatus()
                return
            }
            if let activity, presence?.activity(activity)?.work?.calls.first(where: { $0.id == toolID })?.result != nil { return }
            // Some hosts omit tool.generating and deliver tool.start as the
            // first boundary. Seal the preceding segment once, before it
            // can be committed as an answer. Duplicate tool starts must not
            // seal words belonging to a later segment.
            if presentationToolStarts.insert(toolID).inserted, isStreaming {
                if !streamingText.isEmpty { seal(ledger.sealImplied(live: streamingText), beforeTool: toolID) }
                // Canonical work may not exist at tool.generating. Once the
                // authoritative tool record arrives, recover those notes by ID.
                for remark in ledger.remarks { recordRemark(remark.text, id: remark.id, beforeTool: toolID) }
            }
            if statusBase.endCompaction() { statusBase = .thinking }
            let tool = Self.liveTool(id: toolID, name: name, payload: payload)
            // The work-intent declaration wrapped in the bridge is bookkeeping
            // too: it never becomes the running operation.
            if LiveStatus.isHiddenTool(tool) { refreshStatus(); return }
            sawToolEvent = true
            if !liveTools.contains(where: { !LiveStatus.isHiddenTool($0) }) { batchLine = nil; batchLineIsLead = false }
            toolsInFlight[toolID] = name
            dropAdoptedTools()
            liveTools.removeAll { $0.id == toolID }
            liveTools.append(tool)
            toolStartedAt[toolID] = .now
            noteStartedCall(tool)
            gapTask?.cancel(); gapTask = nil
            gapLine = nil; gapLineSince = nil
            refreshStatus()
        case "connection.request", "connection.update":
            adoptConnectionOffer(payload)
        case "todo.updated":
            let todos = payload["todos"] as? [[String: Any]] ?? []
            let active = todos.first { ($0["status"] as? String) == "in_progress" }
            let text = (active?["activeForm"] as? String) ?? (active?["content"] as? String)
            taskGoal = ActivityText.sanitize(text)
            taskLine = ActivityText.line(fromTask: text)
            refreshStatus()
        case "tool.complete":
            guard let toolID = ActivityWork.callID(payload) else { return }
            if let name = payload["name"] as? String,
               (name == "declare_work_intent" || name.hasSuffix(":declare_work_intent")),
               toolsInFlight[toolID] == nil, !liveTools.contains(where: { $0.id == toolID }) {
                return
            }
            let finished = liveTools.first { $0.id == toolID }
            let finishedShell = finished.map { LiveStatus.kind(of: $0.name) == .shell } ?? false
            toolsInFlight.removeValue(forKey: toolID)
            liveTools.removeAll { $0.id == toolID }
            toolStartedAt.removeValue(forKey: toolID)
            if finishedShell { Task { @MainActor [weak self] in await self?.refreshProcesses() } }
            if liveTools.isEmpty, statusBase != .compacting { statusBase = .thinking }
            // The pause after the last open call names what was just read.
            noteFinishedCall(finished, batchDone: !liveTools.contains(where: { !LiveStatus.isHiddenTool($0) }))
            refreshStatus()
        case "tool.progress":
            let toolID = payload["tool_id"] as? String ?? ""
            if let i = liveTools.firstIndex(where: { $0.id == toolID }),
               let message = payload["message"] as? String, !message.isEmpty, liveTools[i].progress != message {
                liveTools[i].progress = message
                refreshStatus()
            }
        case "message.complete":
            let ending = payload["status"] as? String ?? "completed"
            var shown = payload["text"] as? String
            // A turn that failed without keeping part of an answer carries the host's
            // account of the failure as its text. That is the cause, not a reply: it
            // goes under the turn's closing line, never into a bubble of its own.
            if ["error", "failed"].contains(ending.lowercased()), payload["partial"] as? Bool != true {
                pendingFailure = PendingFailure(cause: (payload["error"] as? String) ?? shown)
                shown = nil
            }
            let receipt = payload["persisted_turn"] as? [String: Any]
            let rowID = receipt?["final_assistant_row_id"].flatMap { Self.rowIdentity(["row_id": $0]) }
            pendingEnding = TurnEnding(status: ending, text: shown,
                                       redelivered: payload["response_reused"] as? Bool == true
                                           || payload["response_previewed"] as? Bool == true,
                                       rowID: rowID)
            refreshSessions()
            if !sessionRunning {
                finishTurn()
                // The work's record closes now. A finished turn leaves the
                // avatar working for a moment, in case a follow-up starts;
                // a failed or stopped one is over at once.
                // Let finishRun clear compaction directly. Publishing another
                // label here would make the end-of-turn grace hold that label.
                let settle = statusBase != .compacting && !["failed", "error", "interrupted"].contains(ending)
                finishRun(settle: settle)
                Task { @MainActor [weak self] in await self?.refreshProcesses() }
            } else if statusBase.endCompaction() {
                refreshStatus()
            }
            if let runtimeID, event["session_id"] as? String == runtimeID { requestRecentTranscript(retryIfUnchanged: true) }
        case "session.info":
            if let incomingGen = payload["execution_generation"] as? Int,
               let currentGen = generation, incomingGen < currentGen { return }
            if let model = payload["model"] as? String, !model.isEmpty {
                if currentModel != model { modelCatalog = nil }
                currentModel = model
                if let shownID { knownModels[shownID] = model }
            }
            if payload["running"] as? Bool == false {
                // The initial idle snapshot often follows the optimistic echo,
                // and an older execution's stop may also arrive during admission.
                if placeholderPending && (activity == nil || activity != turnActivityID) { return }
                if gateway.canonical, let turnActivityID,
                   runningBeforeFrame || presence?.activity(turnActivityID)?.work?.phase.open == true {
                    if let activity, activity != turnActivityID { return }
                    let phase = presence?.activity(turnActivityID)?.work?.phase
                    if runningBeforeFrame || phase == .running || phase == .submitted {
                        // Real hosts send this only before message.start, never
                        // mid-turn. If one does arrive mid-turn the pill stays
                        // working, and a check ends the run unless the turn shows
                        // it is alive, so a lost message.complete cannot leave the
                        // pill stuck.
                        armEndCheck()
                        return
                    }
                    if activity == nil { return }
                }
            }
            // Only a frame that says whether the session runs may end the run:
            // many session.info frames (model, folder, usage) say nothing of it.
            if let provider = payload["provider"] as? String, let catalog = modelCatalog,
               catalog.options.provider != provider { modelCatalog = nil }
            let wasRunning = sessionRunning
            if let running = payload["running"] as? Bool { sessionRunning = running }
            if let updated = payload["execution_generation"] as? Int { generation = updated }
            if payload["running"] as? Bool == false {
                let canonicalGrace = gateway.canonical && pendingEnding == nil && (!toolsInFlight.isEmpty || wasRunning || isStreaming)
                if isStreaming { finishTurn() }
                finishRun(settle: canonicalGrace)
                if wasRunning, let runtimeID, event["session_id"] as? String == runtimeID { requestRecentTranscript() }
            }
        case "session.updated":
            if let updated = payload["execution_generation"] as? Int { generation = updated }
        case "error":
            // The failure is a line of its own, the same kind of row the host
            // stores for it (`failed_turn`), so what is on screen now and what a
            // reload brings are one thing. Whatever the reply had said stays as it
            // was, and an empty reply card is dropped when the turn closes.
            let message = (payload["message"] as? String).map { ChatText.trimmed($0) }.flatMap { $0.isEmpty ? nil : $0 }
                ?? "Something went wrong."
            var line = ChatMessage(isUser: false, text: message)
            line.notice = ChatNotice(kind: .sessionError, retry: nil)
            onAppend?(line)
            pendingEnding = TurnEnding(status: "error", text: nil)
            runOutcome = "Failed"
            if isStreaming { finishTurn() }
            finishRun()
        case "request.cancel":
            if let id = payload["id"] as? String { markRequestWithdrawn(envelopeID: id) }
        case "session.title":
            if let title = payload["title"] as? String, !title.isEmpty,
               let key = (payload["session_id"] as? String) ?? ((event["session_id"] as? String) == runtimeID ? storedKey : nil) {
                applyTitle(title, key: key)
            }
        case "approval.request", "clarify.request":
            // What the host publishes to every viewer of a session, including
            // one that did not start the turn: the same ask a submitter gets
            // as a server request, here as an event.
            let session = event["session_id"] as? String ?? runtimeID ?? ""
            if let frame = Self.promptEnvelope(payload, sessionID: session) { adoptPrompt(frame) }
        case "approval.settled":
            if let id = payload["prompt_id"] as? String {
                approvalSettled(promptID: id, generation: payload["execution_generation"] as? Int)
            }
        case "clarify.settled":
            if let id = payload["prompt_id"] as? String { markRequestWithdrawn(envelopeID: id) }
        default:
            break
        }
    }

    // MARK: - Requests from the host

    func handleServerRequest(_ frame: [String: Any]) {
        guard pendingDetach == nil else { return }
        guard let method = frame["method"] as? String,
              let envelopeID = frame["id"] as? String, !envelopeID.isEmpty,
              let params = frame["params"] as? [String: Any] else { return }
        if let session = params["session_id"] as? String, session != runtimeID { return }
        if collectingReplays { replayedEnvelopes.insert(envelopeID) }
        // A request the host replays on resume (it does,
        // every attach) re-registers onto its existing
        // card — never a second card for the same ask. The
        // card's own copy is kept whole (its request id,
        // choices and questions); only the generation is
        // refreshed so the answer matches the session's
        // current execution.
        if let existing = knownRequestMessages[envelopeID],
           let card = (provideMessages?() ?? []).first(where: { $0.id == existing }),
           let request = card.request {
            refreshReplayedRequest(request, card: card, method: method, params: params, frame: frame)
            return
        }
        // A restored card may have no registry entry yet. Its replay is
        // still authoritative about what is being requested now.
        if let card = (provideMessages?() ?? []).first(where: { $0.request?.envelopeID == envelopeID }),
           let request = card.request {
            refreshReplayedRequest(request, card: card, method: method, params: params, frame: frame)
            return
        }
        let generation = (params["execution_generation"] as? Int) ?? (frame["execution_generation"] as? Int)

        switch method {
        case "approval":
            let requestID = params["request_id"] as? String ?? envelopeID
            var request = PendingRequest(kind: .approval, envelopeID: envelopeID, requestID: requestID)
            request.choices = Self.approvalChoices(params: params)
            request.generation = generation
            request.command = params["command"] as? String
            request.permissionTarget = PermissionTarget.from(params: params)
            let description = params["description"] as? String ?? "Hermes wants to run something."
            request.displayPrompt = description
            var message = ChatMessage(isUser: false, text: description)
            message.request = request
            register(request, messageID: message.id)
            onAppend?(message)
            logRequest(request, text: description, cardID: message.id)
            flushWithdrawals()
        case "clarify":
            var request = PendingRequest(kind: .clarify, envelopeID: envelopeID, requestID: envelopeID)
            request.generation = generation
            request.questions = Self.clarifyQuestions(params: params)
            guard let first = request.questions.first else { return }
            request.displayPrompt = first.text
            var message = ChatMessage(isUser: false, text: first.text)
            message.request = request
            register(request, messageID: message.id)
            onAppend?(message)
            logRequest(request, text: first.text, cardID: message.id)
            flushWithdrawals()
        case "sudo", "secret", "vault.unlock_prompt", "vault.save_login", "vault.code":
            var request = PendingRequest(kind: .credential, envelopeID: envelopeID, requestID: envelopeID)
            request.generation = generation
            request.credentialKind = method
            // The host's own prompt wins; without one, the
            // kind itself says what is needed, in plain
            // words — a bare "needs a value" tells him
            // nothing about what he is being asked for.
            let fallback: String
            switch method {
            case "sudo": fallback = "Hermes needs your Mac password to continue."
            case "vault.unlock_prompt": fallback = "Hermes needs your vault password to continue."
            case "vault.code": fallback = "Hermes needs a verification code to continue."
            case "secret":
                if let name = (params["display_name"] as? String) ?? (params["env_var"] as? String) {
                    fallback = "Hermes needs the secret \(name) to continue."
                } else {
                    fallback = "Hermes needs a secret value to continue."
                }
            default: fallback = "Hermes needs a value to continue."
            }
            let prompt = (params["prompt"] as? String) ?? fallback
            request.displayPrompt = prompt
            var message = ChatMessage(isUser: false, text: prompt)
            message.request = request
            register(request, messageID: message.id)
            onAppend?(message)
            logRequest(request, text: prompt, cardID: message.id)
        default:
            break
        }
    }

    /// Replay must not grant fresh authority to a stale visual description.
    /// Update the live card from the actual replay; a tap holding any older
    /// command/choice/target/credential metadata fails the equality fence.
    private func refreshReplayedRequest(_ previous: PendingRequest, card: ChatMessage, method: String,
                                       params: [String: Any], frame: [String: Any]) {
        let reopenCredential = collectingReplays && previous.kind == .credential
            && previous.resolved == "Delivery unconfirmed" && previous.credentialKind == method
        guard previous.resolved == nil || reopenCredential else { return }
        var request = previous
        if reopenCredential { request.resolved = nil; request.sendFailed = false }
        var description = card.text
        switch (previous.kind, method) {
        case (.approval, "approval"):
            guard (params["request_id"] as? String ?? previous.envelopeID) == previous.requestID else {
                resolve(messageID: card.id, as: "Expired"); return
            }
            let offered = Self.approvalChoices(params: params)
            if let explicit = params["choices"] as? [String],
               explicit.contains(where: { ["once", "session", "always", "deny"].contains($0) }) {
                request.choices = offered
            } else {
                // Incomplete replay metadata can narrow, never expand, the
                // previously displayed approval authority.
                request.choices = previous.choices.filter { offered.contains($0) }
                if !request.choices.contains("deny") { request.choices.append("deny") }
            }
            if let command = params["command"] as? String { request.command = command }
            if let target = PermissionTarget.from(params: params) { request.permissionTarget = target }
            if let text = params["description"] as? String { description = text }
        case (.clarify, "clarify"):
            let questions = Self.clarifyQuestions(params: params)
            guard !questions.isEmpty else { resolve(messageID: card.id, as: "Expired"); return }
            if questions != request.questions {
                request.questions = questions
                request.answers = []
                request.answeredCount = 0
            }
            description = questions[min(max(0, request.answeredCount), questions.count - 1)].text
        case (.credential, _) where previous.credentialKind == method:
            if let prompt = params["prompt"] as? String { description = prompt }
        default:
            resolve(messageID: card.id, as: "Expired")
            return
        }
        request.displayPrompt = description
        if let generation = (params["execution_generation"] as? Int) ?? (frame["execution_generation"] as? Int) {
            request.generation = generation
        }
        register(request, messageID: card.id)
        onUpdate?(card.id) { $0.request = request; $0.text = description }
        logRequest(request, text: description, cardID: card.id)
        flushWithdrawals()
    }

    /// The choice set the host offers, rebuilt the way
    /// Hermex rebuilds it when the host's list is missing or
    /// malformed: deny is always there, and a targeted
    /// request (a folder, a site) never offers "session".
    nonisolated static func approvalChoices(params: [String: Any]) -> [String] {
        let known = ["once", "session", "always", "deny"]
        if let offered = params["choices"] as? [String] {
            let valid = offered.filter { known.contains($0) }
            if !valid.isEmpty { return valid.contains("deny") ? valid : valid + ["deny"] }
        }
        // The host's own fallback (`_approval_request_payload`):
        // a smart-denied request is once/deny only, and
        // "always" is never offered where "session" is not.
        let smartDenied = params["smart_denied"] as? Bool == true
        let targeted = params["kind"] as? String == "access" || params["kind"] as? String == "network"
        let sessionAllowed = params["allow_session"] as? Bool != false
        var choices = ["once"]
        if !smartDenied {
            if !targeted, sessionAllowed { choices.append("session") }
            if params["allow_permanent"] as? Bool != false, targeted || sessionAllowed {
                choices.append("always")
            }
        }
        choices.append("deny")
        return choices
    }

    /// The call that carries one approval decision to the
    /// host. The chosen value travels unchanged: nothing
    /// here may turn an allow into a deny.
    nonisolated static func approvalRespondCall(request: PendingRequest, choice: String, runtimeID: String,
                                                profile: String, canonical: Bool) -> (method: String, params: [String: Any]) {
        if canonical, let generation = request.generation {
            return ("approval.respond", [
                "session_id": runtimeID, "prompt_id": request.requestID,
                "choice": choice, "profile": profile,
                "execution_generation": generation,
            ])
        }
        return ("approval.respond", [
            "session_id": runtimeID, "request_id": request.requestID, "choice": choice,
        ])
    }

    /// How many pending approvals the host says the answer
    /// unblocked. Nil when the reply does not say.
    nonisolated static func approvalResolvedCount(in reply: [String: Any]) -> Int? {
        (reply["resolved"] as? Int) ?? (reply["resolved"] as? NSNumber)?.intValue
    }

    private static func clarifyQuestions(params: [String: Any]) -> [PendingRequest.Question] {
        func clean(_ labels: [String]) -> [String] {
            labels.map { label in
                label.lowercased().hasSuffix("(recommended)")
                    ? String(label.dropLast("(recommended)".count)).trimmingCharacters(in: .whitespaces)
                    : label
            }
        }
        if let batch = params["questions"] as? [[String: Any]], !batch.isEmpty {
            return batch.compactMap { item in
                guard let text = item["question"] as? String else { return nil }
                let choices = clean(item["choices"] as? [String] ?? [])
                return PendingRequest.Question(
                    id: (item["qid"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString,
                    text: text,
                    choices: choices,
                    // The host only offers multiple selection when there
                    // are choices to check (tools/clarify_tool._normalize).
                    multiSelect: (item["multi_select"] as? Bool ?? false) && !choices.isEmpty)
            }
        }
        guard let text = params["question"] as? String else { return [] }
        let choices = clean(params["choices"] as? [String] ?? [])
        return [PendingRequest.Question(id: "single", text: text, choices: choices,
                                        multiSelect: (params["multi_select"] as? Bool ?? false) && !choices.isEmpty)]
    }

    private func markRequestWithdrawn(envelopeID: String) {
        // The message list is RootView's; the update sink
        // finds it by its request's envelope id.
        pendingWithdrawals.insert(envelopeID)
        flushWithdrawals()
    }

    private func withdrawApprovals(requestIDs: [String]) {
        // The visible transcript, not the registration cache, decides which
        // requests are still open (including cards restored from disk).
        for message in provideMessages?() ?? [] {
            guard let request = message.request, request.kind == .approval,
                  request.resolved == nil, requestIDs.contains(request.requestID) else { continue }
            resolve(messageID: message.id, as: "Withdrawn")
        }
    }

    private var sentApprovals: Set<UUID> = []
    private var settledDuringSend: Set<UUID> = []

    private func approvalSettled(promptID: String, generation: Int?) {
        let matches = (provideMessages?() ?? []).filter { message in
            guard let request = message.request, request.kind == .approval,
                  request.resolved == nil,
                  request.requestID == promptID || request.envelopeID == promptID else { return false }
            return generation == nil || generation == request.generation
        }
        guard matches.count == 1, let message = matches.first else { return }
        // Canonical gateways can publish this event before the RPC reply.
        // It confirms that waiting ended, not who chose what. Only the exact
        // local acknowledgement may turn it into an allowed/denied decision.
        if sentApprovals.contains(message.id) {
            settledDuringSend.insert(message.id)
        } else {
            resolve(messageID: message.id, as: "Expired")
        }
    }

    private var pendingWithdrawals: Set<String> = []
    private var knownRequestMessages: [String: UUID] = [:]

    private func flushWithdrawals() {
        for (envelope, messageID) in knownRequestMessages where pendingWithdrawals.contains(envelope) {
            if currentRequest(messageID)?.envelopeID == envelope {
                resolve(messageID: messageID, as: "Withdrawn")
            }
            pendingWithdrawals.remove(envelope)
        }
    }

    // MARK: - Answers

    func answer(messageID: UUID, choice: String) {
        guard let request = requestsByMessage[messageID] else { return }
        Task { await performAnswer(messageID: messageID, request: request, choice: choice, value: nil) }
    }

    /// The same answer, awaitable: what the tests drive.
    func answerAndWait(messageID: UUID, choice: String) async {
        guard let request = requestsByMessage[messageID] else { return }
        await performAnswer(messageID: messageID, request: request, choice: choice, value: nil)
    }

    /// The card's own entry points: the request travels
    /// with the call, so answering never depends on a
    /// registry the tap cannot see.
    func answer(request: PendingRequest, messageID: UUID, choice: String) {
        Task { await performAnswer(messageID: messageID, request: request, choice: choice, value: nil) }
    }

    /// Several checked labels on one question. The host reads a JSON array
    /// string here (tools/clarify_tool._response_status), exactly as
    /// HermesCLI sends it; the card shows the labels themselves.
    func answer(request: PendingRequest, messageID: UUID, selections: [String]) {
        let labels = selections.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !labels.isEmpty else { return }
        answer(request: request, messageID: messageID, choice: Self.multiSelectWire(labels))
    }

    /// The wire form for a multi-select answer: a JSON array of labels, not
    /// a joined sentence — the host splits it back into choices.
    static func multiSelectWire(_ labels: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: labels),
              let wire = String(data: data, encoding: .utf8) else { return "" }
        return wire
    }

    /// What the checked labels read as on the card and in the activity
    /// history: words, never a JSON array.
    static func multiSelectDisplay(_ wire: String) -> String {
        guard let data = wire.data(using: .utf8),
              let labels = try? JSONDecoder().decode([String].self, from: data),
              !labels.isEmpty else { return wire }
        return labels.joined(separator: ", ")
    }

    /// Back to the previous question of a batch. The host keeps every lock
    /// until the last one, so this is a real re-answer there, not a local
    /// edit of something already submitted.
    func previousQuestion(messageID: UUID) {
        guard var request = requestsByMessage[messageID],
              request.kind == .clarify, request.resolved == nil,
              request.questions.count > 1, request.answeredCount > 0 else { return }
        request.answeredCount -= 1
        requestsByMessage[messageID] = request
        onUpdate?(messageID) { message in
            message.request = request
            message.text = request.questions[request.answeredCount].text
        }
    }

    func answerCredential(messageID: UUID, value: String) {
        guard let request = requestsByMessage[messageID] else { return }
        Task { await performAnswer(messageID: messageID, request: request, choice: "", value: value) }
    }

    func answerCredential(request: PendingRequest, messageID: UUID, value: String) {
        Task { await performAnswer(messageID: messageID, request: request, choice: "", value: value) }
    }

    /// Withholding a value: the card settles as skipped
    /// and nothing is sent — the host's request simply
    /// goes unanswered, the way a disconnected client
    /// leaves it.
    func skipCredential(messageID: UUID) {
        guard currentRequest(messageID)?.kind == .credential else { return }
        resolve(messageID: messageID, as: "Skipped")
    }

    func skipCredential(request: PendingRequest, messageID: UUID) {
        guard currentRequest(messageID, matching: request) != nil else { return }
        skipCredential(messageID: messageID)
    }

    /// Records a new host request in the activity history,
    /// open until it is answered, withdrawn or expires.
    private func logRequest(_ request: PendingRequest, text: String, cardID: UUID) {
        if let entry = presence?.requestEntry(envelope: request.envelopeID, cardID: cardID) {
            if request.resolved == nil {
                presence?.confirmRequestStillHeld(envelope: request.envelopeID, cardID: cardID)
                // Use replayed metadata for the unresolved observation only.
                presence?.update(entry.id) {
                    guard !$0.complete else { return }
                    $0.command = request.command
                    $0.permissionTarget = request.permissionTarget
                    $0.summary = text.truncated(to: 160)
                    $0.title = RequestCard.title(for: request).truncated(to: 80)
                }
            }
            return
        }
        let kind: ActivityKind = request.kind == .approval ? .approval : request.kind == .clarify ? .question : .credential
        presence?.log(kind, title: RequestCard.title(for: request), summary: text.truncated(to: 160),
                      complete: false, envelope: request.envelopeID, command: request.command,
                      liveLabel: nil, permissionTarget: request.permissionTarget, requestCardID: cardID,
                      conversation: connection?.server.flatMap { server in
                          storedKey.map { Self.cacheID(server.address, profile, $0) }
                      } ?? shownID)
    }

    private var requestsByMessage: [UUID: PendingRequest] = [:]

    /// The agent is waiting on an answer, so nothing is being typed.
    var waitingOnYou: Bool { !(presence?.openRequests.isEmpty ?? true) }

    /// Each request is registered as its message is
    /// appended, so an answer from the card — or a
    /// withdrawal from the host — finds it again.
    private func register(_ request: PendingRequest, messageID: UUID) {
        requestsByMessage[messageID] = request
        knownRequestMessages[request.envelopeID] = messageID
    }

    /// Cards whose answer is on its way: a second tap on the
    /// same card must not send a second decision, and the
    /// card shows that it is sending.
    @Published private(set) var answeringMessages: Set<UUID> = []

    /// A card that is settled or withdrawn is final: no
    /// tap and no late reply may change it.
    private func currentRequest(_ messageID: UUID, matching expected: PendingRequest? = nil) -> PendingRequest? {
        guard let request = provideMessages?().first(where: { $0.id == messageID })?.request,
              request.resolved == nil else { return nil }
        if let expected {
            guard request.envelopeID == expected.envelopeID, request.requestID == expected.requestID,
                  request.kind == expected.kind, request.generation == expected.generation,
                  request.command == expected.command, request.choices == expected.choices,
                  request.permissionTarget == expected.permissionTarget,
                  request.credentialKind == expected.credentialKind,
                  request.questions == expected.questions, request.displayPrompt == expected.displayPrompt else { return nil }
        }
        return request
    }

    private func isStillOpen(_ messageID: UUID) -> Bool { currentRequest(messageID) != nil }

    private func performAnswer(messageID: UUID, request expected: PendingRequest, choice: String, value: String?) async {
        guard currentRequest(messageID, matching: expected) != nil else { return }
        guard answeringMessages.insert(messageID).inserted else { return }
        let initialConversation = shownID
        let initialProfile = profile
        let initialServer = connection?.server
        let initialAuthority = connection?.authenticationGeneration
        defer {
            answeringMessages.remove(messageID)
            sentApprovals.remove(messageID)
            if settledDuringSend.remove(messageID) != nil,
               currentRequest(messageID, matching: expected) != nil {
                resolve(messageID: messageID, as: "Expired")
            }
        }
        // The card can outlive the connection — he leaves
        // the chat, the app sleeps, the socket drops. A tap
        // must never land in that gap silently: re-attach
        // and wait for the session, then answer.
        if !attached || runtimeID == nil {
            if let connection, connection.state == .connected {
                attach()
                for _ in 0..<50 where runtimeID == nil {
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        }
        guard let request = currentRequest(messageID, matching: expected),
              profile == initialProfile, initialConversation == nil || shownID == initialConversation,
              connection?.server == initialServer, connection?.authenticationGeneration == initialAuthority else { return }
        guard let runtimeID, initialServer == nil || attached else {
            onUpdate?(messageID) { $0.request?.sendFailed = true }
            return
        }
        guard request.kind != .approval || request.choices.contains(choice) else { return }
        register(request, messageID: messageID)
        onUpdate?(messageID) { $0.request?.sendFailed = false }
        let canonicalRequest = gateway.canonical && request.generation != nil
        let owner = gateway
        let sentProfile = profile
        let sentEpoch = attachEpoch
        let sentSocket = controlSocketID
        func stillCurrent() -> Bool {
            gateway === owner && self.runtimeID == runtimeID && profile == sentProfile
                && attachEpoch == sentEpoch && controlSocketID == sentSocket
                && connection?.server == initialServer && connection?.authenticationGeneration == initialAuthority
                && currentRequest(messageID, matching: request) != nil
        }
        do {
            switch request.kind {
            case .approval:
                let call = Self.approvalRespondCall(request: request, choice: choice, runtimeID: runtimeID,
                                                    profile: profile, canonical: canonicalRequest)
                sentApprovals.insert(messageID)
                let reply = try await owner.call(call.method, call.params)
                guard stillCurrent() else { return }
                if canonicalRequest {
                    guard reply["prompt_id"] as? String == request.requestID else {
                        onUpdate?(messageID) { $0.request?.sendFailed = true }
                        return
                    }
                    switch reply["status"] as? String {
                    case "resolved": resolve(messageID: messageID, as: choice)
                    case "already_resolved": resolve(messageID: messageID, as: "Expired")
                    default: onUpdate?(messageID) { $0.request?.sendFailed = true }
                    }
                } else if let count = Self.approvalResolvedCount(in: reply), count >= 0 {
                    resolve(messageID: messageID, as: count == 0 ? "Expired" : choice)
                } else {
                    onUpdate?(messageID) { $0.request?.sendFailed = true }
                }
            case .clarify:
                try await answerClarify(messageID: messageID, request: request, choice: choice,
                                        stillCurrent: stillCurrent)
            case .credential:
                guard let value, stillCurrent() else { return }
                if owner.canonical {
                    owner.respond(id: request.envelopeID, result: ["value": value])
                    resolve(messageID: messageID, as: "Delivery unconfirmed")
                    if let id = presence?.requestEntry(envelope: request.envelopeID, cardID: messageID)?.id {
                        presence?.update(id) { $0.requestAwaitingReconciliation = true }
                    }
                } else {
                    _ = try await owner.call("request.answer", [
                        "id": request.envelopeID, "result": ["value": value],
                    ])
                    guard stillCurrent() else { return }
                    resolve(messageID: messageID, as: "Sent")
                }
            }
        } catch let error as HermesRPCError {
            guard stillCurrent() else { return }
            // The card stays open and says why; the user can
            // answer again. A request the host no longer holds
            // is settled instead of asking forever.
            if error.message.lowercased().contains("not found") || error.message.lowercased().contains("no pending")
                || error.message.lowercased().contains("expired") {
                resolve(messageID: messageID, as: "Expired")
            } else {
                onUpdate?(messageID) { $0.request?.sendFailed = true }
            }
        } catch {
            guard stillCurrent() else { return }
            onUpdate?(messageID) { $0.request?.sendFailed = true }
        }
    }

    private func answerClarify(messageID: UUID, request: PendingRequest, choice: String,
                               stillCurrent: () -> Bool) async throws {
        guard stillCurrent(), let runtimeID else { return }
        let owner = gateway
        let isBatch = request.questions.count > 1
        if isBatch {
            let index = min(request.answeredCount, request.questions.count - 1)
            let current = request.questions[index]
            let shown = current.multiSelect ? Self.multiSelectDisplay(choice) : choice
            let reply = try await owner.call("clarify.lock", [
                "request_id": request.requestID, "question_id": current.id, "answer": choice,
            ])
            guard stillCurrent() else { return }
            // The wait already ended while the card was on screen. That is
            // not an answer, and must not read as one.
            guard (reply["status"] as? String ?? "ok") != "expired" else {
                resolve(messageID: messageID, as: "Expired")
                return
            }
            var updated = request
            if index < updated.answers.count {
                // Re-answering after going back replaces this question's
                // answer; it must not be appended a second time.
                updated.answers[index] = shown
            } else {
                updated.answers.append(shown)
            }
            let remaining = reply["remaining"] as? [Any] ?? []
            if remaining.isEmpty {
                resolve(messageID: messageID, as: updated.answers.joined(separator: " · "))
            } else {
                // The host's own list of unanswered questions decides what
                // comes next, so a re-answer never skips a still-open one.
                let remainingIDs = Set(remaining.compactMap { $0 as? String })
                let next = (0..<updated.questions.count).first { position in
                    remainingIDs.contains(updated.questions[position].id)
                } ?? min(index + 1, updated.questions.count - 1)
                updated.answeredCount = next
                requestsByMessage[messageID] = updated
                onUpdate?(messageID) { message in
                    message.request = updated
                    message.text = updated.questions[next].text
                }
            }
            return
        }
        if gateway.canonical, let generation = request.generation {
            _ = try await owner.call("clarify.respond", [
                "session_id": runtimeID, "prompt_id": request.requestID,
                "answer": choice, "profile": profile, "execution_generation": generation,
            ])
        } else {
            owner.respond(id: request.envelopeID, result: ["answer": choice])
        }
        guard stillCurrent() else { return }
        let single = request.questions.first
        resolve(messageID: messageID,
                as: single?.multiSelect == true ? Self.multiSelectDisplay(choice) : choice)
    }

    private func resolve(messageID: UUID, as answer: String) {
        guard var request = currentRequest(messageID) else { return }
        request.resolved = answer
        request.sendFailed = false
        register(request, messageID: messageID)
        onUpdate?(messageID) { $0.request = request }
        presence?.settleRequest(envelope: request.envelopeID, outcome: PendingRequest.describe(answer), cardID: messageID)
    }
}

// MARK: - Session organization (pins, projects, archive, branches)

extension HermesChat {
    /// Read-only facts for `SessionMutationGuard`. Unlike `canRemoveSession`
    /// this never posts a notice, so the caller decides how to explain it.
    func organizationFacts(for key: String) -> SessionMutationFacts {
        var facts = SessionMutationFacts()
        facts.isMainChat = isMainChat(key)
        facts.mutationInFlight = pendingSessions.contains(key)
        facts.streaming = runningElsewhere.contains(key)
            || (key == currentKey && (isStreaming || sessionRunning))
        // The host's own `is_active` is a recent-activity window, not a live
        // turn; a busy row is still refused by the host (409 session_busy).
        guard let server = connection?.server else { return facts }
        let target = OutgoingTarget(server: server, session: key)
        facts.pendingApproval = parkedApprovals.contains { $0.target == target && $0.state != .settled }
            || (key == currentKey && presence?.openRequests.isEmpty == false)
        do {
            facts.pendingOutgoing = try cache.outgoingIndex().contains { $0.target == target && $0.delivery.isPending }
        } catch {
            facts.unreadableQueue = true
        }
        let id = Self.cacheID(server.address, profile, key)
        if let scope = ComposerDraftScope(server: server, conversation: id), !composerDrafts.items(in: scope).isEmpty {
            facts.localDraft = true
        }
        if let draft = cache.load(id, owner: ConversationOwner(server))?.draft,
           !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            facts.localDraft = true
        }
        return facts
    }

    var organizationScope: SessionOrganizationScope? {
        SessionOrganizationScope(server: connection?.server, authority: connection?.authenticationGeneration)
    }

    /// Signed REST through the exact server captured now, and gateway RPC
    /// only while this canonical socket is attached. Only the two RPC
    /// methods the organization store uses are forwarded.
    func organizationTransport() -> SessionOrganizationTransport? {
        guard let connection, let server = connection.server, connection.state == .connected else { return nil }
        let authority = connection.authenticationGeneration
        let send: @MainActor (SessionOrganizationRequest) async throws -> (status: Int, data: Data) = { request in
            guard connection.server == server, connection.authenticationGeneration == authority else {
                throw HermesFailure.failure("The server or sign-in changed.")
            }
            let (data, response) = try await connection.signedRequest(
                path: request.path, method: request.method, json: request.json,
                query: request.query, stored: server)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        }
        var rpc: (@MainActor (String, [String: Any]) async throws -> [String: Any])?
        if attached && gateway.isOpen && gateway.canonical {
            let owner = gateway
            rpc = { [weak self] method, params in
                guard ["projects.create", "session.branch_stored"].contains(method),
                      let self, self.gateway === owner, connection.server == server,
                      connection.authenticationGeneration == authority else {
                    throw HermesRPCError(code: -1, message: "The server connection changed.")
                }
                return try await owner.call(method, params, timeout: 30)
            }
        }
        return SessionOrganizationTransport(send: send, rpc: rpc)
    }
}
