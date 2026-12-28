import CryptoKit
import Foundation
import SwiftUI

// Feed-owned presentation projection. Version 1 is an internal fixture format,
// not a published host wire protocol. An authenticated #48 adapter must map
// its canonical IDs, authorization epoch, provenance, cursor and feedback.
enum FeedHostCategory: String, Codable, Equatable, CaseIterable {
    case briefing, news, email, messaging, calendar, project, vault
    case agentFinding, opportunity, goal, recommendation, other

    // Presentation categories are extensible. This fallback does not grant
    // source access or change the shared wire contract's raw category token.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard FeedHostProjection.validID(value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid Feed category token")
        }
        self = Self(rawValue: value) ?? .other
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var title: String {
        switch self {
        case .agentFinding: return "Agent finding"
        default: return rawValue.capitalized
        }
    }

    var icon: String {
        switch self {
        case .briefing: return "sun.horizon.fill"
        case .news: return "newspaper.fill"
        case .email: return "envelope.fill"
        case .messaging: return "bubble.left.and.bubble.right.fill"
        case .calendar: return "calendar"
        case .project: return "folder.fill"
        case .vault: return "books.vertical.fill"
        case .agentFinding: return "sparkle.magnifyingglass"
        case .opportunity: return "lightbulb.fill"
        case .goal: return "target"
        case .recommendation: return "star.fill"
        case .other: return "doc.text.fill"
        }
    }

    var emoji: String {
        switch self {
        case .briefing: return "🌅"
        case .news: return "📰"
        case .email: return "✉️"
        case .messaging: return "💬"
        case .calendar: return "📅"
        case .project: return "📁"
        case .vault: return "📚"
        case .agentFinding: return "🔎"
        case .opportunity: return "💼"
        case .goal: return "🎯"
        case .recommendation: return "💡"
        case .other: return "📄"
        }
    }

    var tint: Color {
        switch self {
        case .briefing, .opportunity: return .orange
        case .news, .email, .calendar: return .blue
        case .messaging, .goal: return .green
        case .project, .vault: return .indigo
        case .agentFinding, .recommendation: return .purple
        case .other: return .secondary
        }
    }
}

enum FeedHostOrigin: String, Codable, Equatable {
    case generated, source, agent, idea, unknown
    var title: String {
        switch self {
        case .generated: return "Personal briefing"
        case .source: return "Source update"
        case .agent: return "Agent finding"
        case .idea: return "Related idea"
        case .unknown: return "Origin unavailable"
        }
    }
}

struct FeedHostSource: Codable, Equatable, Identifiable {
    let id: String
    // Extensible: future categories must not require a new client release.
    let category: String
    let revision: String
    let title: String
    let observedAt: Date
    let excerpt: String?
    let url: String?

    var reference: FeedSource {
        FeedSource(kind: .host, recordID: id, messageID: nil)
    }

    var safeURL: URL? {
        guard let url, url.utf8.count <= 2048,
              !url.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) ||
                  CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: url),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    var valid: Bool {
        FeedHostProjection.validID(id) && FeedHostProjection.validID(revision) &&
        FeedHostProjection.validText(category, maximum: 120) &&
        FeedHostProjection.validText(title, maximum: 500) &&
        (excerpt?.count ?? 0) <= 4000 &&
        observedAt.timeIntervalSinceReferenceDate.isFinite &&
        (url == nil || ((url?.count ?? 0) <= 2048 && safeURL != nil))
    }
}

struct FeedHostAttachment: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case calendar, document, link, image, video }
    let id: String
    let kind: Kind
    let sourceID: String
    let title: String
    let subtitle: String?
    let date: Date?
    let location: String?
    // Older cached metadata may not include a source timezone. Do not label
    // device-local time as source time: use an explicitly marked UTC fallback.
    var timeZoneID: String? = nil

    var calendarTimeZone: TimeZone {
        timeZoneID.flatMap { TimeZone(identifier: $0) } ?? TimeZone(secondsFromGMT: 0)!
    }

    var calendarTimeZoneLabel: String {
        timeZoneID ?? "UTC · source time zone unavailable"
    }

    func calendarText(_ date: Date, style: Date.FormatStyle) -> String {
        var sourceStyle = style
        sourceStyle.timeZone = calendarTimeZone
        return date.formatted(sourceStyle)
    }

    var valid: Bool {
        FeedHostProjection.validID(id) && FeedHostProjection.validID(sourceID) &&
        FeedHostProjection.validText(title, maximum: 500) &&
        (subtitle?.count ?? 0) <= 2000 && (location?.count ?? 0) <= 500 &&
        (date?.timeIntervalSinceReferenceDate.isFinite ?? true) &&
        (kind != .calendar || date != nil) &&
        (timeZoneID.map { TimeZone(identifier: $0) != nil } ?? true)
    }
}

/// A contextual next step staged in chat for the person to confirm.
/// It never executes, sends or modifies anything by itself.
struct FeedAction: Codable, Equatable {
    let kind: String
    let label: String
    let objective: String

    static let kinds: Set<String> = ["do_it", "apply", "research", "compare",
        "plan", "draft", "review", "remind", "discuss"]

    var valid: Bool {
        Self.kinds.contains(kind) &&
        FeedHostProjection.validText(label, maximum: 40) &&
        FeedHostProjection.validText(objective, maximum: 400)
    }
}

struct FeedBlockRow: Codable, Equatable {
    let label: String
    let value: String
}

struct FeedBlockPoint: Codable, Equatable {
    let label: String
    let value: Double
}

/// One typed, allowlisted structured block inside a post. Values come from
/// cited evidence and are revalidated by the host before publication.
/// Unknown kinds never reach this type: the wire decoder skips them.
struct FeedBlock: Codable, Equatable, Identifiable {
    let kind: String
    let title: String
    var subtitle: String? = nil
    var rows: [FeedBlockRow]? = nil
    var points: [FeedBlockPoint]? = nil
    /// Destination of a destination block (publisher article or a
    /// non-news discovery type). Optional so blocks cached by older
    /// builds (which never carry it) still decode; required, bounded
    /// HTTPS, and present only for `destinationKinds` (see `valid`).
    var destination: String? = nil
    /// Publisher hero image (wire key `imageURL`). Optional so older
    /// posts decode unchanged; present only for `publisher_article`,
    /// and only ever an allowlisted HTTPS image (see `thumbnailURL`).
    /// An invalid value degrades to nil at decode: the post still
    /// renders, as a plain source line without a hero.
    var imageURL: String? = nil
    /// The source the block's data came from (wire key `source_id`).
    /// Present only for destination blocks; it lets a multi-source post
    /// keep its destination without guessing which source it belongs
    /// to. It names a wire `sources[].source_id`, never a record id.
    /// Optional so older cached posts decode unchanged.
    var sourceID: String? = nil

    static let kinds: Set<String> = ["article", "job", "calendar", "finance",
        "progress", "comparison", "chart", "deadline", "publisher_article",
        // Non-news discovery types (host Task 5.5): a verified vacancy,
        // notice, release, event, programme or forecast keeps its own
        // kind through composition, schema and wire instead of being
        // dropped here as unknown.
        "opportunity", "official_notice", "release", "event",
        "programme", "forecast"]

    /// Kinds that carry a destination link (and its `source_id`).
    /// Only `publisher_article` may also carry a hero image: non-news
    /// types have no reviewed image CDN allowlist.
    static let destinationKinds: Set<String> = ["publisher_article",
        "opportunity", "official_notice", "release", "event",
        "programme", "forecast"]

    /// The only hosts a publisher hero may load from. Unlike the
    /// destination (any bounded HTTPS publisher), an image is fetched
    /// automatically, so its host is allowlisted in the client: a new
    /// publisher image host needs a reviewed client change.
    static let thumbnailHosts: Set<String> = [
        "cdn.mos.cms.futurecdn.net", "www.musicradar.com",
        "devimages-cdn.apple.com", "developer.apple.com",
        "www.swift.org", "www.home-assistant.io",
        // Expanded publisher registry (2026-12-20): mirrors the
        // host IMAGE_HOSTS allowlist and the wire schema pattern,
        // or heroes from these channels silently drop at decode.
        "cdm.link", "www.synthtopia.com", "www.avanderlee.com",
        "9to5mac.com", "i.regiogroei.cloud", "www.rtvutrecht.nl",
        "images.ad.nl", "www.ad.nl", "images.nu.nl", "media.nu.nl",
        "www.zorgwijzer.nl", "tweakers.net",
        "content.presspage.com", "nieuws.ns.nl",
    ]
    static let thumbnailExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "avif",
    ]

    var id: String {
        kind + ":" + title + ":" + (destination ?? "") + ":" + (imageURL ?? "")
    }

    /// The hero image as a validated URL, or nil. HTTPS only, host
    /// allowlisted, bounded length, an image path extension, and no
    /// credentials, port or fragment. A query string is allowed:
    /// publisher CDNs sign and size images through it.
    var thumbnailURL: URL? { Self.validatedThumbnailURL(imageURL) }

    static func validatedThumbnailURL(_ raw: String?) -> URL? {
        guard let raw, raw.utf8.count <= 1024,
              !raw.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) ||
                  CharacterSet.controlCharacters.contains($0)
              }),
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              thumbnailHosts.contains(host),
              components.user == nil, components.password == nil,
              components.port == nil, components.fragment == nil,
              thumbnailExtensions.contains(
                  (components.path as NSString).pathExtension.lowercased())
        else { return nil }
        return components.url
    }

    private enum CodingKeys: String, CodingKey {
        case kind, title, subtitle, rows, points, destination, imageURL, sourceID
    }

    // Custom decoding only to sanitize the hero: a cached block whose
    // imageURL is missing (older builds), malformed or no longer
    // allowlisted decodes with no image instead of failing the post.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(String.self, forKey: .kind)
        title = try container.decode(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        rows = try container.decodeIfPresent([FeedBlockRow].self, forKey: .rows)
        points = try container.decodeIfPresent([FeedBlockPoint].self, forKey: .points)
        destination = try container.decodeIfPresent(String.self, forKey: .destination)
        let rawImage = try? container.decodeIfPresent(String.self, forKey: .imageURL)
        imageURL = kind == "publisher_article" &&
            Self.validatedThumbnailURL(rawImage ?? nil) != nil ? rawImage ?? nil : nil
        sourceID = try container.decodeIfPresent(String.self, forKey: .sourceID)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(title, forKey: .title)
        try container.encodeIfPresent(subtitle, forKey: .subtitle)
        try container.encodeIfPresent(rows, forKey: .rows)
        try container.encodeIfPresent(points, forKey: .points)
        try container.encodeIfPresent(destination, forKey: .destination)
        try container.encodeIfPresent(imageURL, forKey: .imageURL)
        try container.encodeIfPresent(sourceID, forKey: .sourceID)
    }

    init(kind: String, title: String, subtitle: String? = nil,
         rows: [FeedBlockRow]? = nil, points: [FeedBlockPoint]? = nil,
         destination: String? = nil, imageURL: String? = nil, sourceID: String? = nil) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.rows = rows
        self.points = points
        self.destination = destination
        self.imageURL = imageURL
        self.sourceID = sourceID
    }

    /// The destination as a bounded HTTPS URL, or nil. Mirrors the wire
    /// schema bound (512 characters) without hard-coding publisher hosts,
    /// so a future reviewed publisher does not need a client release.
    var destinationURL: URL? {
        guard let destination, destination.utf8.count <= 512,
              !destination.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0) ||
                  CharacterSet.controlCharacters.contains($0)
              }),
              let components = URLComponents(string: destination),
              components.scheme?.lowercased() == "https",
              let host = components.host, host.contains("."),
              components.user == nil, components.password == nil,
              components.port == nil, components.fragment == nil else { return nil }
        return components.url
    }

    var valid: Bool {
        Self.kinds.contains(kind) &&
        FeedHostProjection.validText(title, maximum: 160) &&
        (subtitle.map { FeedHostProjection.validText($0, maximum: 200) } ?? true) &&
        (rows?.count ?? 0) <= 6 &&
        (rows ?? []).allSatisfy {
            FeedHostProjection.validText($0.label, maximum: 80) &&
            FeedHostProjection.validText($0.value, maximum: 120)
        } &&
        (points?.count ?? 0) <= 12 &&
        (points ?? []).allSatisfy {
            FeedHostProjection.validText($0.label, maximum: 40) && $0.value.isFinite
        } &&
        (kind != "chart" || (points?.count ?? 0) >= 2) &&
        // A destination belongs to a destination block and to nothing
        // else; such a block without a bounded HTTPS destination is
        // not a link we may show.
        (Self.destinationKinds.contains(kind)
            ? destinationURL != nil : destination == nil) &&
        // Likewise source_id names a destination block's source only.
        (Self.destinationKinds.contains(kind) || sourceID == nil) &&
        // A hero image likewise belongs only to a publisher article,
        // and only as a validated allowlisted URL. (Decoders drop an
        // invalid image to nil before this check, so a bad image
        // never invalidates the post around it.)
        (kind == "publisher_article"
            ? (imageURL == nil || thumbnailURL != nil)
            : imageURL == nil)
    }
}

struct FeedHostDetails: Codable, Equatable {
    let hostID: String
    let revision: Int64
    let origin: FeedHostOrigin
    let category: FeedHostCategory
    // Semantic update identity is supplied by the worker, not a title hash.
    let noveltyKey: String
    let relevance: Double
    let urgency: Double
    let sources: [FeedHostSource]
    let attachments: [FeedHostAttachment]
    var emoji: String? = nil
    var artwork: String? = nil
    var action: FeedAction? = nil
    var blocks: [FeedBlock]? = nil
    // Wire artifact revision (string) for feedback CAS. Optional so posts
    // cached by older builds still decode; without it feedback for that
    // cached copy cannot be admitted until a sync repopulates it.
    var artifactRevision: String? = nil
    // Host expiration carried on-device so a post leaves the feed when it
    // expires even while the feed stays open. Optional so
    // posts cached by older builds still decode.
    var expiresAt: Date? = nil

    func validates(_ post: FeedPost) -> Bool {
        let ids = Set(sources.map(\.id))
        guard FeedHostProjection.validID(hostID), revision >= 0,
              FeedHostProjection.validID(noveltyKey),
              relevance.isFinite, (0...1).contains(relevance),
              urgency.isFinite, (0...1).contains(urgency),
              !sources.isEmpty, sources.count <= 64,
              sources.allSatisfy(\.valid), ids.count == sources.count,
              Set(post.sources) == Set(sources.map(\.reference)),
              post.sources.count == sources.count,
              let revisions = post.sourceRevisions,
              Set(revisions) == Set(sources.map {
                  FeedEvidenceRevision(source: $0.reference, revision: $0.revision)
              }), revisions.count == sources.count,
              attachments.count <= 16,
              Set(attachments.map(\.id)).count == attachments.count,
              attachments.allSatisfy({ $0.valid && ids.contains($0.sourceID) }),
              (emoji.map { !$0.isEmpty && $0.count <= 8 } ?? true),
              (artwork.map { FeedArtwork.known.contains($0) } ?? true),
              (action?.valid ?? true),
              (artifactRevision.map { FeedHostProjection.validID($0) } ?? true),
              (blocks?.count ?? 0) <= 3,
              (blocks ?? []).allSatisfy(\.valid),
              // A destination must be one of this post's own
              // authorized sources, never a free-standing link.
              (blocks ?? []).allSatisfy({ block in
                  !FeedBlock.destinationKinds.contains(block.kind) ||
                      block.destinationURL.map { allows($0) } == true
              }),
              FeedHostProjection.validText(post.headline, maximum: 500),
              FeedHostProjection.validText(post.body, maximum: 24000),
              FeedHostProjection.validText(post.why, maximum: 4000),
              post.postedAt.timeIntervalSinceReferenceDate.isFinite else { return false }
        return true
    }

    func allows(_ url: URL) -> Bool {
        sources.contains { $0.safeURL == url }
    }
}

struct FeedHostStatus: Codable, Equatable {
    enum Phase: String, Codable { case waiting, generating, ready, failed, unavailable }
    let phase: Phase
    let nextRun: Date?
    let lastEdition: Date?

    var valid: Bool {
        (nextRun?.timeIntervalSinceReferenceDate.isFinite ?? true) &&
        (lastEdition?.timeIntervalSinceReferenceDate.isFinite ?? true)
    }
}

/// Feedback the person gave on an online-only (transient) post, kept
/// durably by host id so a cold launch cannot resurrect a dismissed
/// post or drop a reaction before the host feedback state catches up.
/// Persisted posts carry the same state on the post record itself.
struct FeedLocalFeedback: Codable, Equatable {
    var reaction: FeedReaction? = nil
    /// Distinguishes "cleared the reaction" from "never reacted".
    var reactionIsSet = false
    var dismissed = false
}

struct FeedHostSyncState: Codable, Equatable {
    var watermark: Int64 = 0
    var localFeedback: [String: FeedLocalFeedback]? = nil
    var historyCursor: String?
    var revokedSourceIDs: Set<String> = []
    var removedPostIDs: Set<String> = []
    var status: FeedHostStatus
    var lastSyncedAt: Date
    // Local capacity is not a host deletion or a reason to rewind watermark.
    var historyCacheLimited: Bool? = nil
    // Bounded traversal guard for the provisional opaque history cursor.
    // These are not a second shared synchronization checkpoint.
    var consumedHistoryCursors: Set<String>? = nil
}

struct FeedHostPage: Codable, Equatable {
    enum Kind: String, Codable { case delta, history }
    static let projectionVersion = 1

    let version: Int
    let owner: FeedOwner
    let kind: Kind
    let baseWatermark: Int64
    let watermark: Int64
    let requestedCursor: String?
    let nextCursor: String?
    let editions: [FeedEdition]
    let posts: [FeedPost]
    let revokedSourceIDs: Set<String>
    let removedPostIDs: Set<String>
    let status: FeedHostStatus
    // Signed offline display lease (<= 15 min) measured from receipt with the
    // monotonic clock. nil keeps the earlier in-process verification rule.
    var leaseSeconds: TimeInterval? = nil
    // Host content that is current and authorized but NOT offline-displayable
    // (the host marked offline_display_allowed=false). It may render while the
    // host is verified online, but is never persisted and never renders from
    // cache: the store keeps it in memory only and drops it on verification
    // loss, lease expiry, scope change or restart.
    var transientEditions: [FeedEdition] = []
    var transientPosts: [FeedPost] = []
    /// Authoritative full projection (cold launch, lost delivery
    /// checkpoint): the cache is reconciled to exactly this page.
    /// Persisted host posts and editions absent from the page are
    /// deleted from the cache, so a superseded or deleted post can
    /// never survive in the cache and reappear after relaunch.
    /// Absence is the deletion signal; removed/revoked stay empty.
    var replacesProjection = false
}

enum FeedHostProjection {
    // Payload integrity bounds, not an edition size or ranking ceiling.
    static func validID(_ value: String) -> Bool {
        validText(value, maximum: 1024) &&
        !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    static func validText(_ value: String, maximum: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        value.count <= maximum
    }

    static func validate(_ snapshot: FeedSnapshot) throws {
        let hostPosts = snapshot.posts.filter { $0.hostDetails != nil }
        guard let state = snapshot.hostSync else {
            guard hostPosts.isEmpty else { throw FeedStorageError.invalid }
            return
        }
        // Duplicate edition ids must fail validation below, never trap.
        let editions = Dictionary(snapshot.editions.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        guard state.watermark >= 0, state.status.valid,
              state.lastSyncedAt.timeIntervalSinceReferenceDate.isFinite,
              state.historyCursor.map(validID) ?? true,
              (state.consumedHistoryCursors?.count ?? 0) <= maximumHistoryPages,
              (state.consumedHistoryCursors ?? []).allSatisfy(validID),
              state.revokedSourceIDs.allSatisfy(validID),
              state.removedPostIDs.allSatisfy(validID),
              (state.localFeedback?.count ?? 0) <= 1000,
              (state.localFeedback ?? [:]).keys.allSatisfy(validID),
              Set(hostPosts.compactMap { $0.hostDetails?.hostID }).count == hostPosts.count,
              hostPosts.allSatisfy({ post in
                  guard let details = post.hostDetails,
                        let edition = editions[post.editionID], edition.mode == .host else { return false }
                  return details.validates(post) &&
                      !state.removedPostIDs.contains(details.hostID) &&
                      details.sources.allSatisfy { !state.revokedSourceIDs.contains($0.id) }
              }) else { throw FeedStorageError.invalid }
    }

    // The caller must fence the response to the authenticated request scope.
    // Apply to a copy, then commit the whole page and its checkpoint together.
    // Missing records in an incremental page are not a deletion signal.
    static func apply(_ page: FeedHostPage, to snapshot: inout FeedSnapshot,
                      receivedAt: Date) throws {
        try snapshot.validate(for: snapshot.owner)
        guard snapshot.preferences.allowsHostProjection,
              page.version == FeedHostPage.projectionVersion,
              page.owner == snapshot.owner, page.status.valid,
              receivedAt.timeIntervalSinceReferenceDate.isFinite,
              page.posts.count <= 1000, page.editions.count <= 1000,
              Set(page.posts.map(\.id)).count == page.posts.count,
              Set(page.posts.compactMap { $0.hostDetails?.hostID }).count == page.posts.count,
              Set(page.editions.map(\.id)).count == page.editions.count,
              page.nextCursor.map(validID) ?? true,
              page.requestedCursor.map(validID) ?? true,
              page.revokedSourceIDs.count <= 1000, page.removedPostIDs.count <= 1000,
              page.revokedSourceIDs.allSatisfy(validID),
              page.removedPostIDs.allSatisfy(validID) else { throw FeedStorageError.invalid }

        var next = snapshot
        var state = next.hostSync ?? FeedHostSyncState(status: page.status, lastSyncedAt: receivedAt)
        guard page.baseWatermark == state.watermark, page.watermark >= state.watermark else {
            throw FeedStorageError.invalid
        }
        switch page.kind {
        case .delta:
            guard page.requestedCursor == nil else { throw FeedStorageError.invalid }
            if next.hostSync != nil && page.watermark == state.watermark
                && !page.replacesProjection {
                // A status-only response can retain the current watermark.
                // A full projection at the same watermark is the cold-launch
                // reconciliation and legitimately carries the whole edition.
                guard page.posts.isEmpty, page.editions.isEmpty,
                      page.revokedSourceIDs.isEmpty, page.removedPostIDs.isEmpty else {
                    throw FeedStorageError.invalid
                }
            }
            if next.hostSync == nil || page.nextCursor != nil || page.replacesProjection {
                if page.nextCursor != state.historyCursor {
                    state.consumedHistoryCursors = nil
                }
                state.historyCursor = page.nextCursor
            }
            state.watermark = page.watermark
            state.revokedSourceIDs.formUnion(page.revokedSourceIDs)
            state.removedPostIDs.formUnion(page.removedPostIDs)
            state.status = page.status
        case .history:
            guard next.hostSync != nil, page.watermark == state.watermark,
                  let cursor = state.historyCursor, page.requestedCursor == cursor,
                  page.nextCursor != cursor, page.revokedSourceIDs.isEmpty,
                  page.removedPostIDs.isEmpty else { throw FeedStorageError.invalid }
            var consumed = state.consumedHistoryCursors ?? []
            guard consumed.count < maximumHistoryPages, !consumed.contains(cursor),
                  page.nextCursor.map({ !consumed.contains($0) }) ?? true else {
                throw FeedStorageError.invalid
            }
            consumed.insert(cursor)
            state.consumedHistoryCursors = consumed
            state.historyCursor = page.nextCursor
            if consumed.count == maximumHistoryPages && page.nextCursor != nil {
                state.historyCacheLimited = true
            }
        }

        // A title can be derived from an evicted or revoked source. The old
        // projection has no per-edition provenance, so redact all host titles
        // whenever an explicit tombstone exists, retaining only edition identity.
        let redactTitles = !state.revokedSourceIDs.isEmpty || !state.removedPostIDs.isEmpty
        if redactTitles {
            for index in next.editions.indices where next.editions[index].mode == .host {
                next.editions[index].hostTitle = nil
            }
        }
        for var edition in page.editions {
            guard edition.mode == .host, validID(edition.idempotencyKey),
                  TimeZone(identifier: edition.timeZoneID) != nil,
                  edition.createdAt.timeIntervalSinceReferenceDate.isFinite,
                  edition.hostTitle.map({ validText($0, maximum: 200) }) ?? true else {
                throw FeedStorageError.invalid
            }
            if redactTitles { edition.hostTitle = nil }
            if let index = next.editions.firstIndex(where: { $0.id == edition.id }) {
                // Edition metadata (including host order) is an
                // authoritative upsert in every page kind. The
                // base-watermark fence already rejects stale pages,
                // so a revision here is newer host state -- e.g. a
                // post joining an existing edition. Rejecting it
                // failed the whole page on every retry and hid the
                // edition instead of updating it.
                next.editions[index] = edition
            } else {
                next.editions.append(edition)
            }
        }
        let hostEditionIDs = Set(next.editions.filter { $0.mode == .host }.map(\.id))
        next.posts.removeAll { post in
            guard let details = post.hostDetails else { return false }
            return state.removedPostIDs.contains(details.hostID) ||
                details.sources.contains { state.revokedSourceIDs.contains($0.id) }
        }
        if page.replacesProjection {
            // Reconcile the cache to the authoritative edition: any
            // persisted host post the host no longer delivers was
            // deleted, superseded, expired, excluded or dismissed
            // host-side, and must not survive in the cache.
            let delivered = Set(page.posts.compactMap { $0.hostDetails?.hostID })
            next.posts.removeAll { post in
                guard let details = post.hostDetails else { return false }
                return !delivered.contains(details.hostID)
            }
            let deliveredEditions = Set(page.editions.map(\.id))
            let usedEditions = Set(next.posts.map(\.editionID))
            next.editions.removeAll {
                $0.mode == .host && !deliveredEditions.contains($0.id)
                    && !usedEditions.contains($0.id)
            }
            let deliveredAll = delivered.union(
                page.transientPosts.compactMap { $0.hostDetails?.hostID })
            state.localFeedback = state.localFeedback?.filter {
                deliveredAll.contains($0.key)
            }
        } else if !page.removedPostIDs.isEmpty {
            state.localFeedback = state.localFeedback?.filter {
                !page.removedPostIDs.contains($0.key)
            }
        }
        if state.localFeedback?.isEmpty == true { state.localFeedback = nil }
        for var incoming in page.posts {
            guard let details = incoming.hostDetails, details.validates(incoming),
                  hostEditionIDs.contains(incoming.editionID),
                  incoming.dismissedAt == nil,
                  incoming.feedbackAt == nil else { throw FeedStorageError.invalid }
            // A paginated older edition cannot resurrect revoked material.
            if state.removedPostIDs.contains(details.hostID) ||
                details.sources.contains(where: { state.revokedSourceIDs.contains($0.id) }) {
                continue
            }
            if let existingIndex = next.posts.firstIndex(where: { $0.id == incoming.id }) {
                let existing = next.posts[existingIndex]
                guard let previous = existing.hostDetails,
                      previous.hostID == details.hostID else { throw FeedStorageError.invalid }
                if details.revision < previous.revision { continue }
                // Local feedback is the person's latest word and wins
                // over the host copy, which can lag an unacknowledged
                // tap; the host reaction fills in only when the cache
                // has none (e.g. first delivery after a purge).
                // Same revision, revised derived content (source
                // revision, reaction, artwork): the host copy is
                // authoritative and upserts. Identity is the host id;
                // content revision never makes a live post invalid.
                incoming.reaction = existing.reaction ?? incoming.reaction
                incoming.dismissedAt = existing.dismissedAt
                incoming.feedbackAt = existing.feedbackAt
                next.posts[existingIndex] = incoming
            } else {
                guard !next.posts.contains(where: { $0.hostDetails?.hostID == details.hostID }) else {
                    throw FeedStorageError.invalid
                }
                next.posts.append(incoming)
            }
        }

        // Preserve the prior cache on failure; old local questions are retained
        // on disk but excluded from the host-backed presentation.
        // A history read is not a fresh live authorization/status checkpoint.
        if page.kind == .delta { state.lastSyncedAt = receivedAt }
        next.hostSync = state
        try next.validate(for: snapshot.owner)
        try compact(&next)
        try next.validate(for: snapshot.owner)
        snapshot = next
    }

    // A verified, current delta may contain an explicit deletion alongside a
    // malformed upsert. Apply only the independently valid privacy invalidations;
    // never publish the other data, advance the watermark or renew freshness.
    // The adapter must have established request authority before calling this.
    /// Cumulative merge of online-only content: later pages add to, never
    /// replace, the in-memory set. The host drops content only by explicit
    /// revocation (a removed post host id or a revoked source id).
    static func mergeTransient(editions newEditions: [FeedEdition], posts newPosts: [FeedPost],
                               into editions: inout [FeedEdition], posts: inout [FeedPost],
                               removedPostIDs: Set<String> = [], revokedSourceIDs: Set<String> = []) {
        // A later sync page revising an edition (including its host
        // order) or a post replaces the earlier copy in place; keeping
        // the first copy would freeze stale order/content forever.
        for edition in newEditions {
            if let index = editions.firstIndex(where: { $0.id == edition.id }) {
                editions[index] = edition
            } else { editions.append(edition) }
        }
        for post in newPosts {
            if let index = posts.firstIndex(where: { $0.id == post.id }) {
                posts[index] = post
            } else { posts.append(post) }
        }
        guard !removedPostIDs.isEmpty || !revokedSourceIDs.isEmpty else { return }
        posts.removeAll { post in
            guard let details = post.hostDetails else { return false }
            return removedPostIDs.contains(details.hostID)
                || details.sources.contains { revokedSourceIDs.contains($0.id) }
        }
    }

    /// Online-only content validated on its own terms: bounded,
    /// unique stable identity, valid host details, and an edition
    /// that is delivered with the page or already known. A page
    /// whose transient content fails this is rejected whole, so the
    /// watermark never advances past content that was dropped.
    static func validTransient(_ page: FeedHostPage, knownEditionIDs: Set<UUID>) -> Bool {
        guard page.transientPosts.count <= 1000, page.transientEditions.count <= 1000,
              Set(page.transientPosts.map(\.id)).count == page.transientPosts.count,
              Set(page.transientPosts.compactMap { $0.hostDetails?.hostID }).count
                  == page.transientPosts.count,
              Set(page.transientEditions.map(\.id)).count == page.transientEditions.count
        else { return false }
        let editionIDs = knownEditionIDs.union(page.transientEditions.map(\.id))
        for edition in page.transientEditions {
            guard edition.mode == .host, validID(edition.idempotencyKey),
                  TimeZone(identifier: edition.timeZoneID) != nil,
                  edition.createdAt.timeIntervalSinceReferenceDate.isFinite,
                  edition.hostTitle.map({ validText($0, maximum: 200) }) ?? true
            else { return false }
        }
        return page.transientPosts.allSatisfy { post in
            guard let details = post.hostDetails, details.validates(post),
                  editionIDs.contains(post.editionID),
                  post.dismissedAt == nil, post.feedbackAt == nil else { return false }
            return true
        }
    }

    static func applyRevocationsOnly(_ page: FeedHostPage, to snapshot: inout FeedSnapshot) throws {
        try snapshot.validate(for: snapshot.owner)
        guard page.version == FeedHostPage.projectionVersion, page.owner == snapshot.owner,
              page.kind == .delta, page.requestedCursor == nil,
              snapshot.preferences.allowsHostProjection, var state = snapshot.hostSync,
              page.baseWatermark == state.watermark, page.watermark > state.watermark,
              !page.revokedSourceIDs.isEmpty || !page.removedPostIDs.isEmpty,
              page.revokedSourceIDs.count <= 1000, page.removedPostIDs.count <= 1000,
              page.revokedSourceIDs.allSatisfy(validID), page.removedPostIDs.allSatisfy(validID)
        else { throw FeedStorageError.invalid }
        var next = snapshot
        state.revokedSourceIDs.formUnion(page.revokedSourceIDs)
        state.removedPostIDs.formUnion(page.removedPostIDs)
        next.posts.removeAll { post in
            guard let details = post.hostDetails else { return false }
            return state.removedPostIDs.contains(details.hostID) ||
                details.sources.contains { state.revokedSourceIDs.contains($0.id) }
        }
        for index in next.editions.indices where next.editions[index].mode == .host {
            next.editions[index].hostTitle = nil
        }
        next.hostSync = state
        try next.validate(for: snapshot.owner)
        try compact(&next)
        snapshot = next
    }

    // Bound the old local fixture projection without changing authoritative
    // cursors or tombstones. Prefer the newest editions; evict content only.
    // The shared cache will own lease/epoch-aware retention and feedback.
    static let maximumCachedPosts = 500
    static let maximumHistoryPages = 256

    static func compact(_ snapshot: inout FeedSnapshot) throws {
        guard snapshot.hostSync != nil else { return }
        let original = snapshot
        let editionDates = Dictionary(
            original.editions.map { ($0.id, $0.createdAt) },
            uniquingKeysWith: { first, _ in first })
        let ordered = original.posts.filter { $0.hostDetails != nil }.sorted {
            let lhs = editionDates[$0.editionID] ?? $0.postedAt
            let rhs = editionDates[$1.editionID] ?? $1.postedAt
            if lhs != rhs { return lhs > rhs }
            if $0.postedAt != $1.postedAt { return $0.postedAt > $1.postedAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        func retaining(_ count: Int) -> FeedSnapshot {
            var candidate = original
            let retained = Set(ordered.prefix(count).map(\.id))
            candidate.posts.removeAll { $0.hostDetails != nil && !retained.contains($0.id) }
            // A later delta can reference an edition whose content was evicted.
            // Retain its identity metadata; the shared protocol must provide
            // explicit compaction/reset when metadata itself exhausts capacity.
            if count < ordered.count { candidate.hostSync?.historyCacheLimited = true }
            return candidate
        }
        // Check the actual encoded disk size, not only the number of records.
        // Binary search avoids one full serialization per evicted post.
        var lower = 0
        var upper = min(ordered.count, maximumCachedPosts)
        let encoder = JSONEncoder()
        let ceiling = retaining(upper)
        if try encoder.encode(ceiling).count <= FeedDisk.maximumBytes {
            snapshot = ceiling
            return
        }
        let empty = retaining(0)
        guard try encoder.encode(empty).count <= FeedDisk.maximumBytes else {
            // Do not discard tombstones or legacy user data to force a fit.
            throw FeedStorageError.tooLarge
        }
        var best = empty
        while lower <= upper {
            let middle = lower + (upper - lower) / 2
            let candidate = retaining(middle)
            if try encoder.encode(candidate).count <= FeedDisk.maximumBytes {
                best = candidate
                lower = middle + 1
            } else {
                upper = middle - 1
            }
        }
        snapshot = best
    }

    // Host-provided relevance and urgency are preferred; diversify within each
    // edition without a fixed count. Suppress the same semantic update across
    // editions, including a previously dismissed copy. No inference from text.
    static func visiblePosts(_ snapshot: FeedSnapshot, now: Date = .now) -> [FeedPost] {
        let hostPosts = snapshot.posts.filter { $0.hostDetails != nil }
        let hidden = Set(hostPosts.filter { $0.dismissedAt != nil }.compactMap { $0.hostDetails?.noveltyKey })
        // Task 11.1: the host is the single authoritative personalized
        // ordering. Editions are chronological; within an edition the host's
        // orderedPostIDs (not a phone-side score) decide the order. No
        // second scoring model, and no UUID ordering as the effective rank.
        let editions = snapshot.editions.filter { $0.mode == .host }.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            if $0.slot.rawValue != $1.slot.rawValue { return $0.slot.rawValue < $1.slot.rawValue }
            return $0.id.uuidString < $1.id.uuidString
        }
        var seen = hidden
        var output: [FeedPost] = []
        let byEdition = Dictionary(grouping: hostPosts, by: \.editionID)
        for edition in editions {
            // A host page repeating a post id in orderedPostIDs must not
            // trap; the first (authoritative) position wins.
            let order = Dictionary(
                (edition.orderedPostIDs ?? []).enumerated().map { ($1, $0) },
                uniquingKeysWith: { first, _ in first })
            let pending = (byEdition[edition.id] ?? []).filter {
                $0.dismissedAt == nil &&
                ($0.hostDetails?.expiresAt.map { $0 > now } ?? true)
            }.sorted {
                let lhs = order[$0.id] ?? Int.max
                let rhs = order[$1.id] ?? Int.max
                if lhs != rhs { return lhs < rhs }
                if $0.postedAt != $1.postedAt { return $0.postedAt > $1.postedAt }
                return $0.id.uuidString < $1.id.uuidString
            }
            for post in pending {
                guard let details = post.hostDetails, seen.insert(details.noveltyKey).inserted else { continue }
                output.append(post)
            }
        }
        return output
    }
}

// Native previews never make a background request to a remote asset URL.
// Media references remain clearly labeled until authenticated asset retrieval
// is supplied; document and calendar data are rendered as structured content.
struct FeedHostAttachmentView: View {
    let attachment: FeedHostAttachment
    let source: FeedHostSource?
    var mayOpenURL: (URL) -> Bool = { _ in false }
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if attachment.kind == .calendar {
                HStack(alignment: .center, spacing: 14) {
                    if let date = attachment.date {
                        VStack(spacing: 0) {
                            Text(attachment.calendarText(date, style: .dateTime.month(.abbreviated))).font(.caption.weight(.semibold))
                            Text(attachment.calendarText(date, style: .dateTime.day())).font(.title.bold())
                            Text(attachment.calendarText(date, style: .dateTime.weekday(.abbreviated))).font(.caption)
                        }
                        .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(attachment.calendarText(date, style: Date.FormatStyle(date: .omitted, time: .shortened)))
                                .font(.title2.weight(.semibold))
                                .lineLimit(1)
                            Text(attachment.calendarTimeZoneLabel)
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(attachment.title).font(.subheadline.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            if let location = attachment.location {
                                Text(location).font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .top) {
                    LinearGradient(colors: [.teal, .blue], startPoint: .leading, endPoint: .trailing)
                        .frame(height: 3)
                        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12))
                }
            } else if attachment.kind == .image || attachment.kind == .video {
                // The reference design renders media full-width with 12pt corners and a 16:9
                // default ratio. The host does not ship media bytes yet, so
                // this is the framed placeholder the media will fill.
                ZStack {
                    Color(.secondarySystemBackground)
                    Image(systemName: icon).font(.system(size: 28, weight: .medium)).foregroundStyle(.secondary)
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel(attachment.title)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: icon).font(.title2).foregroundStyle(.secondary)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(attachment.title).font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        if let subtitle = attachment.subtitle {
                            Text(subtitle).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let excerpt = source?.excerpt, !excerpt.isEmpty {
                            Text(excerpt).font(.subheadline).lineLimit(5)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel("Source excerpt: " + excerpt)
                        }
                        if let url = source?.safeURL {
                            Button("Open source") {
                                guard mayOpenURL(url) else { return }
                                openURL(url)
                            }
                            .font(.subheadline)
                            .frame(minHeight: 44, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
                .background(Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var icon: String {
        switch attachment.kind {
        case .calendar: return "calendar"
        case .document: return "doc.text"
        case .link: return "link"
        case .image: return "photo"
        case .video: return "play.rectangle"
        }
    }
}

// The injected client is an adapter boundary, not a network protocol.
// Implementations must verify the shared owner/authorization epoch before
// returning a page. No production transport is provided by this feature.
struct FeedHostRequest: Equatable {
    let kind: FeedHostPage.Kind
    let watermark: Int64
    let cursor: String?
}

enum FeedHostClientError: Error {
    case offline, temporarilyUnavailable, unavailable, invalid, authorizationRequired
    // Scope/epoch changed or the checkpoint cannot be resumed: purge the host
    // projection and synchronize from zero. Not a permanent failure.
    case resetRequired
    // Host personalization (master or Feed surface) is disabled: purge.
    case disabled
}

// Local read admission only; host generation remains the worker's job.
// Use the existing foreground poll, never a second timer or failure budget.
struct FeedReadRetry {
    private(set) var failures = 0
    private(set) var nextAttempt: TimeInterval = 0
    private(set) var automaticBlocked = false

    func permits(now: TimeInterval, force: Bool) -> Bool {
        force || (!automaticBlocked && now >= nextAttempt)
    }

    mutating func begin(now: TimeInterval) {
        nextAttempt = now + 60
    }

    mutating func succeed(now: TimeInterval) {
        failures = 0
        automaticBlocked = false
        nextAttempt = now + 60
    }

    mutating func fail(_ error: FeedHostClientError, now: TimeInterval) {
        switch error {
        case .offline, .temporarilyUnavailable:
            failures = min(failures + 1, 4)
            automaticBlocked = false
            nextAttempt = now + [60, 120, 300, 600][failures - 1]
        case .invalid, .unavailable, .authorizationRequired, .disabled:
            automaticBlocked = true
        case .resetRequired:
            automaticBlocked = false
            nextAttempt = now
        }
    }

    // Cancellation does not increment a retry count or unblock a permanent error.
    mutating func interrupted(now: TimeInterval) {
        if failures == 0 && !automaticBlocked { nextAttempt = now }
    }
}

// UI-domain observations, NOT a new wire schema. The shared client must map
// current revision/epoch and own durable admission, retries and acknowledgements.
// A false return means the observation was not durably admitted.
struct FeedInteractionIntent: Equatable {
    enum Kind: Equatable {
        case impression(session: UUID, minimumVisibleFraction: Double, visibleMilliseconds: Int)
        case feedback(reaction: FeedReaction?, dismissed: Bool)
        case discuss
        /// The person took an idea into their chat (ideas only).
        case accept
    }
    let id: UUID
    let postID: UUID
    let hostID: String
    let projectionRevision: Int64
    let occurredAt: Date
    let kind: Kind
    var artifactRevision: String? = nil
    var artifactKind = "feed_post"
}

@MainActor
protocol FeedInteractionSink {
    func admit(_ intent: FeedInteractionIntent, scope: CocoSettingsScope,
               connection: HermesConnection) -> Bool
    /// Durably queue the standing Feed instructions for the host, so host
    /// generation steers by the same text the sheet saved locally. False
    /// means not admitted (no verified enrollment / no durable queue);
    /// the local save stands either way.
    func admitInstructions(_ text: String, scope: CocoSettingsScope,
                           connection: HermesConnection) -> Bool
}

extension FeedInteractionSink {
    func admitInstructions(_ text: String, scope: CocoSettingsScope,
                           connection: HermesConnection) -> Bool { false }
}

// No generation, download, row construction or onAppear is an impression.
struct FeedImpressionQualification {
    static func qualifies(visibleFraction: Double, milliseconds: Int, foreground: Bool) -> Bool {
        foreground && visibleFraction.isFinite && (0.5...1).contains(visibleFraction) &&
            (1000...3_600_000).contains(milliseconds)
    }
}

@MainActor
protocol FeedHostClient {
    func page(for request: FeedHostRequest, scope: CocoSettingsScope,
              connection: HermesConnection) async throws -> FeedHostPage
    /// Whether this client may serve the scope at all. A client without a
    /// verified enrollment for the scope must leave the local Feed untouched.
    func serves(_ scope: CocoSettingsScope) -> Bool
}

extension FeedHostClient {
    func serves(_ scope: CocoSettingsScope) -> Bool { true }
}

#if DEBUG
// Explicit synthetic native acceptance seam. Never reads an actual host,
// even if a fixture launch flag is accidentally used on a real profile.
struct FeedHostFixtureClient: FeedHostClient {
    private let anchor = Date(timeIntervalSince1970: 1_800_000_000)

    func page(for request: FeedHostRequest, scope: CocoSettingsScope,
              connection: HermesConnection) async throws -> FeedHostPage {
        guard scope.isCurrent(connection), scope.server.installID == "feed-fixture",
              scope.server.address == "https://feed-fixture.invalid",
              scope.profile == "default", let owner = FeedOwner(scope.server)
        else { throw FeedHostClientError.invalid }
        if CommandLine.arguments.contains("-feedHostProjectionOffline") { throw FeedHostClientError.offline }
        if CommandLine.arguments.contains("-feedHostProjectionFailure") { throw FeedHostClientError.invalid }
        if CommandLine.arguments.contains("-feedHostProjectionAuthorizationRequired") {
            throw FeedHostClientError.authorizationRequired
        }
        let status = FeedHostStatus(phase: .ready, nextRun: anchor.addingTimeInterval(3600), lastEdition: anchor)
        if request.kind == .history {
            guard request.watermark == 1, request.cursor == "fixture-older" else { throw FeedHostClientError.invalid }
            let batch = edition(number: 2, slot: .evening, date: anchor.addingTimeInterval(-86400))
            let item = post(number: 8, edition: batch, category: .vault,
                            title: "Archived workshop notes", body: "The archived checklist records the materials and venue access.")
            return FeedHostPage(version: 1, owner: owner, kind: .history,
                baseWatermark: 1, watermark: 1, requestedCursor: request.cursor, nextCursor: nil,
                editions: [batch], posts: [item], revokedSourceIDs: [], removedPostIDs: [], status: status)
        }
        guard request.cursor == nil, (0...1).contains(request.watermark) else { throw FeedHostClientError.invalid }
        let initial = request.watermark == 0
        let empty = CommandLine.arguments.contains("-feedHostProjectionEmpty")
        let batch = edition(number: 1, slot: .morning, date: anchor)
        let items = [
            post(number: 1, edition: batch, category: .calendar, title: "Workshop planning session",
                 body: "The organizer confirmed a planning session in Room 4. Bring the revised outline."),
            post(number: 2, edition: batch, category: .email, title: "Venue confirmation",
                 body: "The organizer reserved Room 4 and confirmed that equipment is available."),
            post(number: 3, edition: batch, category: .project, title: "Review completed",
                 body: "The tracker records an approved first draft and two remaining action items."),
            post(number: 4, edition: batch, category: .news, title: "Local library funding",
                 body: "The fictional public notice opens a community workshop grant on Monday."),
            post(number: 5, edition: batch, category: .goal, title: "First milestone recorded",
                 body: "The practice tracker confirms three completed sessions this week."),
            post(number: 6, edition: batch, category: .agentFinding, title: "Materials research",
                 body: "The research result identifies an available supplier and the confirmed delivery window."),
            richPost(number: 7, edition: batch, category: .opportunity, artwork: "briefcase",
                     title: "Apply for the workshop coordinator role",
                     body: "A fictional community centre is hiring a part-time coordinator. Applications close on Friday.",
                     action: FeedAction(kind: "apply", label: "Help me apply",
                         objective: "Help me draft an application for the fictional workshop coordinator role."),
                     blocks: [FeedBlock(kind: "job", title: "Workshop coordinator",
                         subtitle: "Fictional community centre",
                         rows: [FeedBlockRow(label: "Place", value: "Exampletown"),
                                FeedBlockRow(label: "Type", value: "Part-time"),
                                FeedBlockRow(label: "Closes", value: "Friday")])]),
            richPost(number: 10, edition: batch, category: .news, artwork: "technology",
                     title: "Example Publisher explains the fixture release",
                     body: "The fictional [publisher article](https://example.com/fixture-article) summarises what changed.",
                     action: FeedAction(kind: "review", label: "Review this",
                         objective: "Explain what this fictional publisher article changes."),
                     blocks: [FeedBlock(kind: "publisher_article", title: "Example Publisher",
                         subtitle: "2027-01-15",
                         destination: "https://example.com/fixture-article",
                         imageURL: "https://cdn.mos.cms.futurecdn.net/V6SvrcSrgkGPXjNbAgMyNf-750-80.jpg.webp")],
                     sourceTitle: "Example Publisher",
                     sourceURL: "https://example.com/fixture-article"),
            richPost(number: 9, edition: batch, category: .news, artwork: "globe",
                     title: "Library funding opens for community workshops",
                     body: "The fictional council confirmed a new grant round. Workshop groups can apply from Monday.",
                     action: FeedAction(kind: "research", label: "Research this",
                         objective: "Research the fictional library workshop grant and who can apply."),
                     blocks: [FeedBlock(kind: "chart", title: "Grant applications by month",
                         points: [FeedBlockPoint(label: "Sep", value: 12),
                                  FeedBlockPoint(label: "Oct", value: 19),
                                  FeedBlockPoint(label: "Nov", value: 27)])])
        ]
        return FeedHostPage(version: 1, owner: owner, kind: .delta,
            baseWatermark: request.watermark, watermark: 1, requestedCursor: nil,
            nextCursor: initial && !empty ? "fixture-older" : nil,
            editions: initial && !empty ? [batch] : [], posts: initial && !empty ? items : [],
            revokedSourceIDs: [], removedPostIDs: [], status: status)
    }

    private func identifier(_ number: Int, prefix: String) -> UUID {
        // Both components are constants controlled by this fixture.
        UUID(uuidString: prefix + String(format: "%012d", number))!
    }

    private func edition(number: Int, slot: FeedEdition.Slot, date: Date) -> FeedEdition {
        FeedEdition(id: identifier(number, prefix: "00000000-0000-4000-8001-"), slot: slot,
                    timeZoneID: "UTC", createdAt: date, mode: .host, modelIdentifier: nil,
                    idempotencyKey: "fixture-edition-\(number)")
    }

    private func richPost(number: Int, edition: FeedEdition, category: FeedHostCategory,
                          artwork: String, title: String, body: String,
                          action: FeedAction, blocks: [FeedBlock],
                          sourceTitle: String? = nil, sourceURL: String? = nil) -> FeedPost {
        var item = post(number: number, edition: edition, category: category, title: title, body: body,
                        sourceTitle: sourceTitle, sourceURL: sourceURL)
        item.hostDetails?.artwork = artwork
        item.hostDetails?.action = action
        item.hostDetails?.blocks = blocks
        return item
    }

    private func post(number: Int, edition: FeedEdition, category: FeedHostCategory,
                      title: String, body: String,
                      sourceTitle: String? = nil, sourceURL: String? = nil) -> FeedPost {
        let source = FeedHostSource(id: "fixture-source-\(number)", category: category.rawValue,
            revision: "fixture-r1", title: sourceTitle ?? "Synthetic " + category.title,
            observedAt: edition.createdAt, excerpt: body, url: sourceURL)
        var attachment = FeedHostAttachment(id: "fixture-preview-\(number)",
            kind: category == .calendar ? .calendar : .document,
            sourceID: source.id, title: title, subtitle: category == .calendar ? nil : "Synthetic record",
            date: category == .calendar ? anchor : nil, location: category == .calendar ? "Room 4" : nil)
        if category == .calendar { attachment.timeZoneID = "America/Los_Angeles" }
        return FeedPost(id: identifier(number, prefix: "00000000-0000-4000-8002-"), editionID: edition.id,
            headline: title, body: body, postedAt: edition.createdAt, category: .update,
            sources: [source.reference], why: "This synthetic record is relevant to the workshop fixture.",
            sourceRevisions: [FeedEvidenceRevision(source: source.reference, revision: source.revision)],
            hostDetails: FeedHostDetails(hostID: "fixture-post-\(number)", revision: 1,
                origin: .source, category: category, noveltyKey: "fixture-novelty-\(number)",
                relevance: Double(10 - number) / 10, urgency: 0.5,
                // A publisher post carries no preview attachment, matching
                // the host projection: hero plus source line, no card.
                sources: [source],
                attachments: sourceURL == nil ? [attachment] : []))
    }
}
#endif

// MARK: - Personalization v1 signed bootstrap/sync (ADR-072, contracts/personalization/v1)
//
// BEGIN PersonalizationWireCore
// Pure protocol core: strict JSON, signed request/response transcripts, envelope
// and SyncPage validation, transaction staging and the in-memory projection.
// It depends only on Foundation and CryptoKit so standalone probes can compile
// it verbatim. It never chooses an endpoint: every request goes to the route
// named by a verified enrollment, and nothing here falls back to another
// credential, route or unsigned reply.

enum PersonalizationWireError: Error, Equatable {
    /// No verified enrollment exists for this exact server/profile scope.
    case notEnrolled
    /// Network failure, redirect, oversized, or unsigned/unverifiable reply.
    /// Never treated as authority, data or a host decision.
    case transport
    /// A verified reply that violates the contract.
    case invalid
    /// A signed error envelope with its fixed diagnostic code.
    case host(code: String, retryAfter: Int?)
    /// Purge every projection for the scope and bootstrap/snapshot again.
    case resetRequired
}

enum PersonalizationWire {
    static let maxSequence: Int64 = 9_007_199_254_740_991
    static let maxRequestBytes = 512 * 1024
    static let maxPageBytes = 512 * 1024
    static let maxDepth = 24
    static let pageLimit = 50
    static let maximumLeaseSeconds: TimeInterval = 15 * 60
    static let dataRoutes: Set<String> = ["/v1/bootstrap", "/v1/sync", "/v1/coverage", "/v1/preview",
                                          "/v1/feedback", "/v1/impressions", "/v1/settings"]
    static let requestHeaders = ["enrollment", "installation", "scope", "profile", "issued-at", "nonce", "signature"]

    static func validID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...128).contains(bytes.count) else { return false }
        func alnum(_ b: UInt8) -> Bool { (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) }
        return alnum(bytes[0]) && bytes.dropFirst().allSatisfy { alnum($0) || $0 == 95 || $0 == 46 || $0 == 58 || $0 == 45 }
    }

    static func validCategory(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...64).contains(bytes.count), (97...122).contains(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
    }

    /// Lengths are Unicode scalar counts. LF and TAB are the only permitted
    /// controls; C1 controls and bidi overrides/isolates are rejected.
    static func validText(_ value: String, maximum: Int) -> Bool {
        let scalars = value.unicodeScalars
        guard !scalars.isEmpty, scalars.count <= maximum else { return false }
        return !scalars.contains { scalar in
            let v = scalar.value
            return (v < 0x20 && v != 0x09 && v != 0x0A) || (0x7F...0x9F).contains(v) ||
                (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
        }
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Canonical unpadded base64url of exactly `size` bytes, or nil.
    static func decodeBase64url(_ value: String, size: Int) -> Data? {
        guard value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
            (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        var text = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: text), data.count == size, base64url(data) == value else { return nil }
        return data
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    /// RFC 3339 UTC with exactly three fractional digits and a real calendar date.
    static func date(_ value: String) -> Date? {
        let b = Array(value.utf8)
        guard b.count == 24 else { return nil }
        let digits: Set<Int> = [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18, 20, 21, 22]
        for (i, c) in b.enumerated() {
            switch i {
            case 4, 7: guard c == 45 else { return nil }
            case 10: guard c == 84 else { return nil }
            case 13, 16: guard c == 58 else { return nil }
            case 19: guard c == 46 else { return nil }
            case 23: guard c == 90 else { return nil }
            default: guard digits.contains(i), (48...57).contains(c) else { return nil }
            }
        }
        func number(_ start: Int, _ count: Int) -> Int {
            b[start..<(start + count)].reduce(0) { $0 * 10 + Int($1 - 48) }
        }
        var parts = DateComponents()
        parts.year = number(0, 4); parts.month = number(5, 2); parts.day = number(8, 2)
        parts.hour = number(11, 2); parts.minute = number(14, 2); parts.second = number(17, 2)
        guard (1...12).contains(parts.month!), (1...31).contains(parts.day!), parts.hour! < 24,
              parts.minute! < 60, parts.second! < 60, let whole = utc.date(from: parts) else { return nil }
        let check = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: whole)
        guard check.year == parts.year, check.month == parts.month, check.day == parts.day,
              check.hour == parts.hour, check.minute == parts.minute, check.second == parts.second else { return nil }
        return whole.addingTimeInterval(Double(number(20, 3)) / 1000)
    }

    static func stamp(_ date: Date) -> String {
        let milliseconds = max(0, Int64((date.timeIntervalSince1970 * 1000).rounded(.down)))
        let (whole, ms) = milliseconds.quotientAndRemainder(dividingBy: 1000)
        let c = utc.dateComponents([.year, .month, .day, .hour, .minute, .second],
                                   from: Date(timeIntervalSince1970: TimeInterval(whole)))
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", c.year!, c.month!, c.day!,
                      c.hour!, c.minute!, c.second!, Int(ms))
    }
}

// MARK: Strict JSON

indirect enum PersonalizationJSON: Equatable {
    case null, bool(Bool), integer(Int64), number(Double), string(String)
    case array([PersonalizationJSON]), object([String: PersonalizationJSON])
}

/// Rejects invalid UTF-8, duplicate keys, nesting deeper than 24, integers
/// outside the 53-bit range, non-finite numbers and trailing data. Booleans
/// and integers stay distinct, unlike JSONSerialization's NSNumber.
struct PersonalizationJSONParser {
    private let bytes: [UInt8]
    private var index = 0

    static func parse(_ data: Data) throws -> PersonalizationJSON {
        guard String(data: data, encoding: .utf8) != nil else { throw PersonalizationWireError.invalid }
        var parser = PersonalizationJSONParser(bytes: Array(data))
        parser.whitespace()
        let value = try parser.value(depth: 1)
        parser.whitespace()
        guard parser.index == parser.bytes.count else { throw PersonalizationWireError.invalid }
        return value
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private mutating func whitespace() {
        while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
    }

    private mutating func literal(_ text: String, _ value: PersonalizationJSON) throws -> PersonalizationJSON {
        let expected = Array(text.utf8)
        guard index + expected.count <= bytes.count,
              Array(bytes[index..<(index + expected.count)]) == expected else { throw PersonalizationWireError.invalid }
        index += expected.count
        return value
    }

    private mutating func value(depth: Int) throws -> PersonalizationJSON {
        guard depth <= PersonalizationWire.maxDepth, index < bytes.count else { throw PersonalizationWireError.invalid }
        switch bytes[index] {
        case 0x7B: // {
            index += 1
            var object: [String: PersonalizationJSON] = [:]
            whitespace()
            if index < bytes.count, bytes[index] == 0x7D { index += 1; return .object(object) }
            while true {
                whitespace()
                guard index < bytes.count, bytes[index] == 0x22 else { throw PersonalizationWireError.invalid }
                let key = try string()
                whitespace()
                guard index < bytes.count, bytes[index] == 0x3A else { throw PersonalizationWireError.invalid }
                index += 1
                whitespace()
                let item = try value(depth: depth + 1)
                guard object.updateValue(item, forKey: key) == nil else { throw PersonalizationWireError.invalid }
                whitespace()
                guard index < bytes.count else { throw PersonalizationWireError.invalid }
                if bytes[index] == 0x2C { index += 1; continue }
                guard bytes[index] == 0x7D else { throw PersonalizationWireError.invalid }
                index += 1
                return .object(object)
            }
        case 0x5B: // [
            index += 1
            var array: [PersonalizationJSON] = []
            whitespace()
            if index < bytes.count, bytes[index] == 0x5D { index += 1; return .array(array) }
            while true {
                whitespace()
                array.append(try value(depth: depth + 1))
                whitespace()
                guard index < bytes.count else { throw PersonalizationWireError.invalid }
                if bytes[index] == 0x2C { index += 1; continue }
                guard bytes[index] == 0x5D else { throw PersonalizationWireError.invalid }
                index += 1
                return .array(array)
            }
        case 0x22: return .string(try string())
        case 0x74: return try literal("true", .bool(true))
        case 0x66: return try literal("false", .bool(false))
        case 0x6E: return try literal("null", .null)
        case 0x2D, 0x30...0x39: return try number()
        default: throw PersonalizationWireError.invalid
        }
    }

    private mutating func hex4() throws -> UInt32 {
        guard index + 4 <= bytes.count else { throw PersonalizationWireError.invalid }
        var result: UInt32 = 0
        for byte in bytes[index..<(index + 4)] {
            let digit: UInt32
            switch byte {
            case 0x30...0x39: digit = UInt32(byte - 0x30)
            case 0x41...0x46: digit = UInt32(byte - 0x41 + 10)
            case 0x61...0x66: digit = UInt32(byte - 0x61 + 10)
            default: throw PersonalizationWireError.invalid
            }
            result = result * 16 + digit
        }
        index += 4
        return result
    }

    private mutating func string() throws -> String {
        index += 1 // opening quote
        var out: [UInt8] = []
        while true {
            guard index < bytes.count else { throw PersonalizationWireError.invalid }
            let byte = bytes[index]
            index += 1
            switch byte {
            case 0x22:
                return String(decoding: out, as: UTF8.self)
            case 0x5C:
                guard index < bytes.count else { throw PersonalizationWireError.invalid }
                let escape = bytes[index]
                index += 1
                switch escape {
                case 0x22: out.append(0x22)
                case 0x5C: out.append(0x5C)
                case 0x2F: out.append(0x2F)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                case 0x6E: out.append(0x0A)
                case 0x72: out.append(0x0D)
                case 0x74: out.append(0x09)
                case 0x75:
                    var code = try hex4()
                    if (0xD800...0xDBFF).contains(code) {
                        guard index + 2 <= bytes.count, bytes[index] == 0x5C, bytes[index + 1] == 0x75 else {
                            throw PersonalizationWireError.invalid
                        }
                        index += 2
                        let low = try hex4()
                        guard (0xDC00...0xDFFF).contains(low) else { throw PersonalizationWireError.invalid }
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(code) {
                        throw PersonalizationWireError.invalid
                    }
                    guard let scalar = Unicode.Scalar(code) else { throw PersonalizationWireError.invalid }
                    out.append(contentsOf: Array(String(Character(scalar)).utf8))
                default: throw PersonalizationWireError.invalid
                }
            default:
                guard byte >= 0x20 else { throw PersonalizationWireError.invalid }
                out.append(byte)
            }
        }
    }

    private mutating func number() throws -> PersonalizationJSON {
        let start = index
        func digits() -> Int {
            let first = index
            while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
            return index - first
        }
        if bytes[index] == 0x2D { index += 1 }
        guard index < bytes.count else { throw PersonalizationWireError.invalid }
        if bytes[index] == 0x30 {
            index += 1
        } else {
            guard digits() > 0 else { throw PersonalizationWireError.invalid }
        }
        var integral = true
        if index < bytes.count, bytes[index] == 0x2E {
            index += 1
            integral = false
            guard digits() > 0 else { throw PersonalizationWireError.invalid }
        }
        if index < bytes.count, bytes[index] == 0x65 || bytes[index] == 0x45 {
            index += 1
            integral = false
            if index < bytes.count, bytes[index] == 0x2B || bytes[index] == 0x2D { index += 1 }
            guard digits() > 0 else { throw PersonalizationWireError.invalid }
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        if integral {
            guard let value = Int64(text), abs(value) <= PersonalizationWire.maxSequence else {
                throw PersonalizationWireError.invalid
            }
            return .integer(value)
        }
        guard let value = Double(text), value.isFinite else { throw PersonalizationWireError.invalid }
        return .number(value)
    }
}

/// Closed-object accessor: the key set must match the schema exactly.
struct PersonalizationFields {
    let values: [String: PersonalizationJSON]

    init(_ value: PersonalizationJSON, exactly keys: Set<String>) throws {
        guard case .object(let object) = value, Set(object.keys) == keys else { throw PersonalizationWireError.invalid }
        values = object
    }

    private func fail<T>() throws -> T { throw PersonalizationWireError.invalid }

    func isNull(_ key: String) -> Bool { values[key] == .null }

    func string(_ key: String) throws -> String {
        guard case .string(let value)? = values[key] else { return try fail() }
        return value
    }

    func id(_ key: String) throws -> String {
        let value = try string(key)
        guard PersonalizationWire.validID(value) else { return try fail() }
        return value
    }

    func optionalID(_ key: String) throws -> String? { isNull(key) ? nil : try id(key) }

    func category(_ key: String) throws -> String {
        let value = try string(key)
        guard PersonalizationWire.validCategory(value) else { return try fail() }
        return value
    }

    func text(_ key: String, maximum: Int) throws -> String {
        let value = try string(key)
        guard PersonalizationWire.validText(value, maximum: maximum) else { return try fail() }
        return value
    }

    func optionalText(_ key: String, maximum: Int) throws -> String? {
        isNull(key) ? nil : try text(key, maximum: maximum)
    }

    func choice(_ key: String, _ allowed: Set<String>) throws -> String {
        let value = try string(key)
        guard allowed.contains(value) else { return try fail() }
        return value
    }

    func integer(_ key: String, minimum: Int64 = 0, maximum: Int64 = PersonalizationWire.maxSequence) throws -> Int64 {
        guard case .integer(let value)? = values[key], (minimum...maximum).contains(value) else { return try fail() }
        return value
    }

    func optionalInteger(_ key: String, maximum: Int64 = PersonalizationWire.maxSequence) throws -> Int64? {
        isNull(key) ? nil : try integer(key, maximum: maximum)
    }

    func bool(_ key: String) throws -> Bool {
        guard case .bool(let value)? = values[key] else { return try fail() }
        return value
    }

    func optionalBool(_ key: String) throws -> Bool? { isNull(key) ? nil : try bool(key) }

    func unit(_ key: String) throws -> Double {
        let value: Double
        switch values[key] {
        case .integer(let number)?: value = Double(number)
        case .number(let number)?: value = number
        default: return try fail()
        }
        guard value.isFinite, (0...1).contains(value) else { return try fail() }
        return value
    }

    func date(_ key: String) throws -> Date {
        guard let value = PersonalizationWire.date(try string(key)) else { return try fail() }
        return value
    }

    func optionalDate(_ key: String) throws -> Date? { isNull(key) ? nil : try date(key) }

    func array(_ key: String, minimum: Int = 0, maximum: Int) throws -> [PersonalizationJSON] {
        guard case .array(let value)? = values[key], (minimum...maximum).contains(value.count) else { return try fail() }
        return value
    }

    func ids(_ key: String, minimum: Int = 0, maximum: Int) throws -> [String] {
        let items = try array(key, minimum: minimum, maximum: maximum).map { item -> String in
            guard case .string(let value) = item, PersonalizationWire.validID(value) else { return try fail() }
            return value
        }
        guard Set(items).count == items.count else { return try fail() }
        return items
    }

    func raw(_ key: String) throws -> PersonalizationJSON {
        guard let value = values[key] else { return try fail() }
        return value
    }
}

// MARK: Scope, enrollment audience and signatures

struct PersonalizationScope: Equatable, Hashable {
    let installationID: String
    let principalID: String
    let profileID: String
    let scopeID: String
    let epoch: Int64

    init(installationID: String, principalID: String, profileID: String, scopeID: String, epoch: Int64) {
        self.installationID = installationID
        self.principalID = principalID
        self.profileID = profileID
        self.scopeID = scopeID
        self.epoch = epoch
    }

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["installation_id", "principal_id", "profile_id",
                                                           "scope_id", "authorization_epoch"])
        self.init(installationID: try f.id("installation_id"), principalID: try f.id("principal_id"),
                  profileID: try f.id("profile_id"), scopeID: try f.id("scope_id"),
                  epoch: try f.integer("authorization_epoch", minimum: 1))
    }

    var json: [String: Any] {
        ["installation_id": installationID, "principal_id": principalID, "profile_id": profileID,
         "scope_id": scopeID, "authorization_epoch": NSNumber(value: epoch)]
    }
}

/// Values pinned by a verified local-administrator enrollment (ADR-072-A).
/// Every signed audience value and every response scope is compared to it.
struct PersonalizationAudience: Equatable {
    let enrollmentID: String
    let installationID: String
    let principalID: String
    let profileID: String
    let scopeID: String
    let installationPublicKey: Data // pinned Ed25519 identity, 32 bytes

    func owns(_ scope: PersonalizationScope) -> Bool {
        scope.installationID == installationID && scope.principalID == principalID &&
            scope.profileID == profileID && scope.scopeID == scopeID
    }
}

struct PersonalizationSignedRequest {
    let route: String
    let body: Data
    let nonce: String
    let headers: [(String, String)]
}

enum PersonalizationSignature {
    static func requestTranscript(route: String, audience: PersonalizationAudience, issuedAt: String,
                                  nonce: String, body: Data) -> Data {
        Data(([ "COCO-PERSONALIZATION-V1", "POST", route, audience.enrollmentID, audience.installationID,
                audience.scopeID, audience.profileID, issuedAt, nonce, PersonalizationWire.sha256Hex(body)
              ].joined(separator: "\n") + "\n").utf8)
    }

    static func responseTranscript(route: String, audience: PersonalizationAudience, nonce: String,
                                   status: Int, epoch: String, body: Data) -> Data {
        Data(([ "COCO-PERSONALIZATION-RESPONSE-V1", "POST", route, audience.enrollmentID, audience.installationID,
                audience.scopeID, audience.profileID, nonce, String(format: "%03d", status), epoch,
                PersonalizationWire.sha256Hex(body)
              ].joined(separator: "\n") + "\n").utf8)
    }

    /// Detached Ed25519 proof in exactly the seven X-Coco headers. The body is
    /// signed as the exact bytes that will be transmitted; no query string.
    static func sign(route: String, body: Data, audience: PersonalizationAudience, issuedAt: Date,
                     nonce: Data, signer: (Data) throws -> Data) throws -> PersonalizationSignedRequest {
        guard PersonalizationWire.dataRoutes.contains(route), nonce.count == 32,
              body.count <= PersonalizationWire.maxRequestBytes else { throw PersonalizationWireError.invalid }
        let issued = PersonalizationWire.stamp(issuedAt)
        let encodedNonce = PersonalizationWire.base64url(nonce)
        let signature = try signer(requestTranscript(route: route, audience: audience, issuedAt: issued,
                                                     nonce: encodedNonce, body: body))
        guard signature.count == 64 else { throw PersonalizationWireError.invalid }
        return PersonalizationSignedRequest(route: route, body: body, nonce: encodedNonce, headers: [
            ("Content-Type", "application/json"),
            ("X-Coco-Enrollment", audience.enrollmentID),
            ("X-Coco-Installation", audience.installationID),
            ("X-Coco-Scope", audience.scopeID),
            ("X-Coco-Profile", audience.profileID),
            ("X-Coco-Issued-At", issued),
            ("X-Coco-Nonce", encodedNonce),
            ("X-Coco-Signature", PersonalizationWire.base64url(signature)),
        ])
    }

    /// Restrict dashboard admission to canonical reads on the signed-in origin.
    static func permitsRead(_ url: URL, on base: URL) -> Bool {
        func clean(_ components: URLComponents) -> Bool {
            components.scheme == "https" && components.user == nil && components.password == nil
                && components.query == nil && components.fragment == nil
        }
        guard let a = URLComponents(url: base, resolvingAgainstBaseURL: false), clean(a),
              let b = URLComponents(url: url, resolvingAgainstBaseURL: false), clean(b) else { return false }
        guard let host = a.host, !host.isEmpty, host.lowercased() == b.host?.lowercased(),
              (a.port ?? 443) == (b.port ?? 443),
              a.percentEncodedPath.isEmpty || a.percentEncodedPath == "/" else { return false }
        return b.percentEncodedPath == "/api/plugins/coco-personalization/v1/bootstrap"
            || b.percentEncodedPath == "/api/plugins/coco-personalization/v1/sync"
            || b.percentEncodedPath == "/api/plugins/coco-personalization/v1/feedback"
            || b.percentEncodedPath == "/api/plugins/coco-personalization/v1/settings"
    }

    /// Only proof fields may originate in the reader, never dashboard credentials.
    static let allowedHeaders: [String] = ["content-type"] + PersonalizationWire.requestHeaders.map { "x-coco-" + $0 }

    static func outboundHeaders(_ headers: [(String, String)]) throws -> [(String, String)] {
        let names = headers.map { $0.0.lowercased() }
        guard names.count == allowedHeaders.count, Set(names) == Set(allowedHeaders),
              headers.allSatisfy({ name, value in
                  !value.isEmpty && value.utf8.count <= 256 &&
                      value.utf8.allSatisfy { (0x21...0x7E).contains($0) } &&
                      name.utf8.allSatisfy { (0x21...0x7E).contains($0) && $0 != UInt8(ascii: ":") }
              }),
              headers.first(where: { $0.0.lowercased() == "content-type" })?.1 == "application/json" else {
            throw PersonalizationWireError.invalid
        }
        return headers
    }

    /// Verifies the pinned installation signature before any byte is decoded.
    /// Returns the signed epoch token: a decimal epoch, or nil for "-".
    static func verifyResponse(route: String, audience: PersonalizationAudience, nonce: String, status: Int,
                               cacheControl: String?, epochHeader: String?, signatureHeader: String?,
                               body: Data) throws -> Int64? {
        guard (100...599).contains(status), body.count <= PersonalizationWire.maxPageBytes,
              let epochHeader, let signatureHeader,
              let signature = PersonalizationWire.decodeBase64url(signatureHeader, size: 64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: audience.installationPublicKey)
        else { throw PersonalizationWireError.transport }
        let epoch: Int64?
        if epochHeader == "-" {
            epoch = nil
        } else {
            guard !epochHeader.isEmpty, epochHeader.utf8.allSatisfy({ (48...57).contains($0) }),
                  epochHeader.first != "0", let value = Int64(epochHeader),
                  (1...PersonalizationWire.maxSequence).contains(value) else { throw PersonalizationWireError.transport }
            epoch = value
        }
        let transcript = responseTranscript(route: route, audience: audience, nonce: nonce, status: status,
                                            epoch: epochHeader, body: body)
        guard key.isValidSignature(signature, for: transcript) else { throw PersonalizationWireError.transport }
        // The signature binds status and body; no-store is still required at ingress.
        let directives = Set((cacheControl ?? "").lowercased().split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) })
        guard directives.contains("no-store") else { throw PersonalizationWireError.invalid }
        return epoch
    }
}

// MARK: Envelopes

struct PersonalizationDeviceLanguage: Equatable {
    static let version = 1
    let revision: String
    let tag: String?

    /// Canonical language[-Script][-REGION] only: no private-use or extensions.
    static func canonicalTag(_ value: String) -> String? {
        guard value.utf8.count <= 12, value.utf8.allSatisfy({ $0 < 128 }),
              value.range(of: #"\A[a-z]{2,3}(?:-[a-z]{4})?(?:-(?:[a-z]{2}|[0-9]{3}))?\z"#,
                          options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let parts = value.lowercased().split(separator: "-")
        guard let language = parts.first, !["und", "mul", "zxx", "mis"].contains(String(language))
        else { return nil }
        let normalized = parts.dropFirst().map { part -> String in
            if part.count == 4 { return part.prefix(1).uppercased() + part.dropFirst() }
            if ["latn", "Cyrl", "Arab", "Hebr", "Thai", "Hani", "Hira", "Kana", "Grek",
                "Armn", "Geor", "Adlm", "Hmng", "Mand", "Mong", "Phnx", "Tibt", "Hang",
                "Cher", "Cans", "Tfng", "Vaii", "Yiii"].contains(part) { return part.uppercased() }
            return part.uppercased()
        }
        return ([String(language)] + normalized).joined(separator: "-")
    }

    init(_ value: PersonalizationJSON) throws {
        let fields = try PersonalizationFields(value, exactly: ["version", "revision", "tag"])
        guard try fields.integer("version", maximum: Int64(Self.version)) == Int64(Self.version)
        else { throw PersonalizationWireError.invalid }
        revision = try fields.id("revision")
        tag = try fields.optionalText("tag", maximum: 12)
        if let tag, Self.canonicalTag(tag) != tag { throw PersonalizationWireError.invalid }
    }
}

struct PersonalizationSettings: Equatable {
    let id: String
    let revision: String
    let enabled: Bool
    let feedEnabled: Bool
    let ideasEnabled: Bool
    let excludedCategories: Set<String>
    /// Standing Feed instructions saved from the customize pill, once the
    /// host has received them. Absent on hosts that predate the field.
    var feedInstructions: String? = nil
    private(set) var deviceLanguage: PersonalizationDeviceLanguage?

    init(id: String, revision: String, enabled: Bool, feedEnabled: Bool, ideasEnabled: Bool,
         excludedCategories: Set<String>, feedInstructions: String? = nil) {
        self.id = id; self.revision = revision; self.enabled = enabled
        self.feedEnabled = feedEnabled; self.ideasEnabled = ideasEnabled
        self.excludedCategories = excludedCategories
        self.feedInstructions = feedInstructions
    }

    init(_ value: PersonalizationJSON, allowsDeviceLanguage: Bool = false) throws {
        let base: Set<String> = ["id", "revision", "enabled", "feed_enabled",
                                 "ideas_enabled", "excluded_categories"]
        guard case .object(let values) = value else { throw PersonalizationWireError.invalid }
        var keys = base
        if values["feed_instructions"] != nil { keys.insert("feed_instructions") }
        if allowsDeviceLanguage, values["feed_device_language"] != nil { keys.insert("feed_device_language") }
        let f = try PersonalizationFields(value, exactly: keys)
        let excluded = try f.array("excluded_categories", maximum: 128).map { item -> String in
            guard case .string(let token) = item, PersonalizationWire.validCategory(token) else {
                throw PersonalizationWireError.invalid
            }
            return token
        }
        guard Set(excluded).count == excluded.count else { throw PersonalizationWireError.invalid }
        let instructions = f.values["feed_instructions"] == nil
            ? nil : try f.text("feed_instructions", maximum: 4000)
        if let instructions {
            guard !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw PersonalizationWireError.invalid }
        }
        self.init(id: try f.id("id"), revision: try f.id("revision"), enabled: try f.bool("enabled"),
                  feedEnabled: try f.bool("feed_enabled"), ideasEnabled: try f.bool("ideas_enabled"),
                  excludedCategories: Set(excluded), feedInstructions: instructions)
        if allowsDeviceLanguage, let value = f.values["feed_device_language"] {
            deviceLanguage = try PersonalizationDeviceLanguage(value)
        }
    }
}

struct PersonalizationBootstrap: Equatable {
    let scope: PersonalizationScope
    let highWatermark: Int64
    let leaseExpiresAt: Date
    let enabled: Bool
    let settings: PersonalizationSettings
}

struct PersonalizationAck: Equatable {
    let eventID: String
    let applied: Bool
    let currentWatermark: Int64
    let feedbackRevision: String?
}

enum PersonalizationEnvelope {
    case bootstrap(PersonalizationBootstrap)
    case syncPage(PersonalizationScope, PersonalizationJSON)
    case ack(PersonalizationAck)
    case settings(PersonalizationSettings)
    case error(code: String, retryable: Bool, retryAfter: Int?)

    static let errorCodes: Set<String> = ["unauthenticated", "forbidden", "stale_epoch", "stale_revision",
        "reset_required", "invalid_request", "unsupported_schema", "rate_limited", "unavailable",
        "reconfirmation_required", "replay_detected", "admission_unavailable"]

    /// Decodes a reply whose signature was already verified. A success status
    /// must carry the expected kind; any other status must be an error envelope.
    /// The signed epoch header must equal the envelope scope epoch.
    static func decode(_ body: Data, status: Int, signedEpoch: Int64?, expected: String,
                       audience: PersonalizationAudience,
                       allowsDeviceLanguage: Bool = false) throws -> PersonalizationEnvelope {
        let f = try PersonalizationFields(try PersonalizationJSONParser.parse(body),
                                          exactly: ["schema_version", "kind", "scope", "data"])
        guard try f.integer("schema_version", minimum: 1, maximum: 1) == 1 else { throw PersonalizationWireError.invalid }
        let kind = try f.string("kind")
        if kind == "error" {
            guard !(200...299).contains(status) else { throw PersonalizationWireError.invalid }
            if !f.isNull("scope") {
                let scope = try PersonalizationScope(try f.raw("scope"))
                guard audience.owns(scope), signedEpoch == scope.epoch else { throw PersonalizationWireError.invalid }
            } else {
                guard signedEpoch == nil else { throw PersonalizationWireError.invalid }
            }
            let d = try PersonalizationFields(try f.raw("data"), exactly: ["code", "retryable", "retry_after_seconds"])
            return .error(code: try d.choice("code", errorCodes), retryable: try d.bool("retryable"),
                          retryAfter: try d.optionalInteger("retry_after_seconds", maximum: 3600).map {
                              guard $0 >= 1 else { throw PersonalizationWireError.invalid }
                              return Int($0)
                          })
        }
        guard status == 200, kind == expected else { throw PersonalizationWireError.invalid }
        let scope = try PersonalizationScope(try f.raw("scope"))
        guard audience.owns(scope), signedEpoch == scope.epoch else { throw PersonalizationWireError.invalid }
        switch kind {
        case "bootstrap":
            let d = try PersonalizationFields(try f.raw("data"), exactly: ["supported_versions", "high_watermark",
                                                                           "lease_expires_at", "enabled", "settings"])
            guard try d.array("supported_versions", minimum: 1, maximum: 1) == [.integer(1)] else {
                throw PersonalizationWireError.invalid
            }
            return .bootstrap(PersonalizationBootstrap(scope: scope, highWatermark: try d.integer("high_watermark"),
                leaseExpiresAt: try d.date("lease_expires_at"), enabled: try d.bool("enabled"),
                settings: try PersonalizationSettings(try d.raw("settings"))))
        case "sync_page":
            return .syncPage(scope, try f.raw("data"))
        case "personalization_settings":
            return .settings(try PersonalizationSettings(try f.raw("data"),
                                                         allowsDeviceLanguage: allowsDeviceLanguage))
        case "ack":
            let d = try PersonalizationFields(try f.raw("data"), exactly: ["event_id", "applied",
                                                                           "current_watermark", "feedback_revision"])
            return .ack(PersonalizationAck(eventID: try d.id("event_id"), applied: try d.bool("applied"),
                currentWatermark: try d.integer("current_watermark"),
                feedbackRevision: try d.optionalID("feedback_revision")))
        default:
            throw PersonalizationWireError.invalid
        }
    }

    static func requestBody(kind: String, scope: PersonalizationScope, data: [String: Any]) throws -> Data {
        let envelope: [String: Any] = ["schema_version": NSNumber(value: 1), "kind": kind,
                                       "scope": scope.json, "data": data]
        let body = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes])
        guard body.count <= PersonalizationWire.maxRequestBytes else { throw PersonalizationWireError.invalid }
        return body
    }
}

// MARK: SyncPage entities

struct PersonalizationEvidence: Equatable, Hashable {
    let sourceID, recordID, revision, grantID, grantRevision: String

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["source_id", "record_id", "revision", "grant_id", "grant_revision"])
        sourceID = try f.id("source_id"); recordID = try f.id("record_id"); revision = try f.id("revision")
        grantID = try f.id("grant_id"); grantRevision = try f.id("grant_revision")
    }
}

/// Verified generation binding shared by editions and proposals. Diagnostic
/// output has no such binding, so it can never decode as Feed or Ideas content.
struct PersonalizationGeneration: Equatable {
    let inferenceMode, providerID, modelID, runID: String

    init(_ f: PersonalizationFields) throws {
        inferenceMode = try f.choice("inference_mode", ["local", "remote"])
        providerID = try f.id("provider_id"); modelID = try f.id("model_id"); runID = try f.id("generation_run_id")
    }
}

struct PersonalizationEdition: Equatable {
    let id, revision, slotKey, kind, timezone: String
    let createdAt: Date
    let sourceWatermark: Int64
    let postIDs: [String]
    let generation: PersonalizationGeneration

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["id", "revision", "slot_key", "kind", "timezone", "created_at",
            "source_watermark", "post_ids", "inference_mode", "provider_id", "model_id", "generation_run_id"])
        id = try f.id("id"); revision = try f.id("revision"); slotKey = try f.id("slot_key")
        kind = try f.choice("kind", ["morning", "midday", "evening", "event", "manual"])
        timezone = try f.text("timezone", maximum: 64)
        guard TimeZone(identifier: timezone) != nil else { throw PersonalizationWireError.invalid }
        createdAt = try f.date("created_at"); sourceWatermark = try f.integer("source_watermark")
        postIDs = try f.ids("post_ids", minimum: 1, maximum: 8)
        generation = try PersonalizationGeneration(f)
    }
}

struct PersonalizationPost: Equatable {
    let id, revision, editionID, category, title, body, why, semanticKey: String
    let sources: [PersonalizationEvidence]
    let previewIDs: [String]
    let createdAt: Date
    let expiresAt: Date?
    let relevance, urgency, usefulness: Double
    let offlineDisplayAllowed: Bool
    var emoji: String? = nil
    var artwork: String? = nil
    var action: FeedAction? = nil
    var blocks: [FeedBlock] = []

    init(_ value: PersonalizationJSON) throws {
        guard case .object(let object) = value else { throw PersonalizationWireError.invalid }
        let required: Set<String> = ["id", "revision", "edition_id", "category", "title", "body",
            "why", "semantic_key", "sources", "preview_ids", "created_at", "expires_at", "relevance", "urgency",
            "usefulness", "offline_display_allowed"]
        // Optional rich fields may be absent (older hosts). Anything else
        // unknown still fails closed.
        guard required.isSubset(of: Set(object.keys)),
              Set(object.keys).isSubset(of: required.union(["emoji", "artwork", "action", "blocks"]))
        else { throw PersonalizationWireError.invalid }
        var padded = object
        for key in ["emoji", "artwork", "action", "blocks"] where padded[key] == nil {
            padded[key] = .null
        }
        let f = try PersonalizationFields(.object(padded),
            exactly: required.union(["emoji", "artwork", "action", "blocks"]))
        id = try f.id("id"); revision = try f.id("revision"); editionID = try f.id("edition_id")
        category = try f.category("category"); title = try f.text("title", maximum: 160)
        body = try f.text("body", maximum: 8000); why = try f.text("why", maximum: 1000)
        semanticKey = try f.id("semantic_key")
        sources = try f.array("sources", minimum: 1, maximum: 24).map(PersonalizationEvidence.init)
        guard Set(sources).count == sources.count else { throw PersonalizationWireError.invalid }
        previewIDs = try f.ids("preview_ids", maximum: 8)
        createdAt = try f.date("created_at"); expiresAt = try f.optionalDate("expires_at")
        relevance = try f.unit("relevance"); urgency = try f.unit("urgency"); usefulness = try f.unit("usefulness")
        offlineDisplayAllowed = try f.bool("offline_display_allowed")
        if !f.isNull("emoji") {
            let value = try f.text("emoji", maximum: 8)
            guard !value.contains(where: { $0.isLetter || $0.isNumber }) else {
                throw PersonalizationWireError.invalid
            }
            emoji = value
        }
        if !f.isNull("artwork") {
            let value = try f.string("artwork")
            // Unknown artwork degrades to the category fallback, not failure.
            artwork = FeedArtwork.known.contains(value) ? value : nil
        }
        if !f.isNull("action") {
            let a = try PersonalizationFields(try f.raw("action"),
                exactly: ["kind", "label", "objective"])
            let parsed = FeedAction(kind: try a.string("kind"),
                label: try a.text("label", maximum: 40),
                objective: try a.text("objective", maximum: 400))
            guard parsed.valid else { throw PersonalizationWireError.invalid }
            action = parsed
        }
        if !f.isNull("blocks") {
            // Unknown block kinds degrade gracefully: skipped, never fatal.
            blocks = try f.array("blocks", maximum: 3).compactMap { item in
                guard case .object(let block) = item,
                      case .string(let kind)? = block["kind"],
                      FeedBlock.kinds.contains(kind) else { return nil }
                let keys = Set(block.keys)
                guard keys.isSubset(of: ["kind", "title", "subtitle", "rows", "points",
                                         "destination", "imageURL", "source_id"]),
                      keys.contains("title") else { throw PersonalizationWireError.invalid }
                var paddedBlock = block
                for key in ["subtitle", "rows", "points", "destination", "imageURL", "source_id"]
                where paddedBlock[key] == nil {
                    paddedBlock[key] = .null
                }
                let b = try PersonalizationFields(.object(paddedBlock),
                    exactly: ["kind", "title", "subtitle", "rows", "points",
                              "destination", "imageURL", "source_id"])
                var rows: [FeedBlockRow]? = nil
                if !b.isNull("rows") {
                    rows = try b.array("rows", maximum: 6).map { row in
                        let r = try PersonalizationFields(row, exactly: ["label", "value"])
                        return FeedBlockRow(label: try r.text("label", maximum: 80),
                                            value: try r.text("value", maximum: 120))
                    }
                }
                var points: [FeedBlockPoint]? = nil
                if !b.isNull("points") {
                    points = try b.array("points", maximum: 12).map { point in
                        let r = try PersonalizationFields(point, exactly: ["label", "value"])
                        let number: Double
                        switch try r.raw("value") {
                        case .integer(let value): number = Double(value)
                        case .number(let value): number = value
                        default: throw PersonalizationWireError.invalid
                        }
                        guard number.isFinite else { throw PersonalizationWireError.invalid }
                        return FeedBlockPoint(label: try r.text("label", maximum: 40), value: number)
                    }
                }
                // A destination is meaningful only on a destination
                // block. On any other kind it is dropped, never
                // carried as a free-standing link.
                let destination = FeedBlock.destinationKinds.contains(kind)
                    ? try b.optionalText("destination", maximum: 512) : nil
                // A hero image is decoration, never a reason to drop
                // the article: anything that is not a validated
                // allowlisted HTTPS image URL (wrong host, scheme,
                // extension, oversized, or not even a string) becomes
                // nil and the post renders without a hero.
                var imageURL: String? = nil
                if kind == "publisher_article",
                   case .string(let raw)? = try? b.raw("imageURL"),
                   FeedBlock.validatedThumbnailURL(raw) != nil {
                    imageURL = raw
                }
                // The block's own source, when present. It maps the
                // destination to a specific wire source
                // (sources[].source_id) so a multi-source post does
                // not drop the block (see feedPost).
                let sourceID = FeedBlock.destinationKinds.contains(kind)
                    ? try b.optionalText("source_id", maximum: 128) : nil
                let parsed = FeedBlock(kind: kind, title: try b.text("title", maximum: 160),
                    subtitle: try b.optionalText("subtitle", maximum: 200),
                    rows: rows, points: points, destination: destination,
                    imageURL: imageURL, sourceID: sourceID)
                // A destination block whose destination is missing or
                // not bounded HTTPS degrades like an unknown kind: the
                // block is skipped and the post survives without a link.
                if FeedBlock.destinationKinds.contains(kind),
                   parsed.destinationURL == nil { return nil }
                guard parsed.valid else { throw PersonalizationWireError.invalid }
                return parsed
            }
        }
    }
}

struct PersonalizationRequirement: Equatable {
    let capabilityID, revision, operationID: String
    let connectionID, connectionRevision, grantID, grantRevision: String?

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["capability_id", "revision", "connection_id", "operation_id",
            "connection_revision", "capability_grant_id", "capability_grant_revision"])
        capabilityID = try f.id("capability_id"); revision = try f.id("revision"); operationID = try f.id("operation_id")
        connectionID = try f.optionalID("connection_id"); connectionRevision = try f.optionalID("connection_revision")
        grantID = try f.optionalID("capability_grant_id"); grantRevision = try f.optionalID("capability_grant_revision")
        guard (connectionID == nil) == (connectionRevision == nil), (grantID == nil) == (grantRevision == nil) else {
            throw PersonalizationWireError.invalid
        }
    }
}

struct PersonalizationProposal: Equatable {
    enum Readiness: String { case ready, needs_info, needs_authorization, blocked }
    let id, revision, category, title, summary, detail, suitability, outcome, semanticKey, readinessReason: String
    let sources: [PersonalizationEvidence]
    let previewIDs: [String]
    let deliverables: [(title: String, description: String)]
    let requirements: [PersonalizationRequirement]
    let missingInformation: [String]
    let readiness: Readiness
    let createdAt: Date
    let expiresAt: Date?
    let relevance, urgency, usefulness: Double
    /// Display-only: no generated execution is admitted from a proposal.
    let executionOffer: String
    let offlineDisplayAllowed: Bool
    let generation: PersonalizationGeneration

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision && lhs.title == rhs.title && lhs.summary == rhs.summary &&
            lhs.detail == rhs.detail && lhs.sources == rhs.sources && lhs.readiness == rhs.readiness &&
            lhs.deliverables.map(\.title) == rhs.deliverables.map(\.title) &&
            lhs.deliverables.map(\.description) == rhs.deliverables.map(\.description)
    }

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["id", "revision", "category", "title", "summary", "detail",
            "suitability", "outcome", "semantic_key", "sources", "preview_ids", "deliverables", "requirements",
            "missing_information", "readiness", "readiness_reason", "created_at", "expires_at", "relevance", "urgency",
            "usefulness", "execution_offer", "offline_display_allowed", "inference_mode", "provider_id", "model_id",
            "generation_run_id"])
        id = try f.id("id"); revision = try f.id("revision"); category = try f.category("category")
        title = try f.text("title", maximum: 160); summary = try f.text("summary", maximum: 600)
        detail = try f.text("detail", maximum: 2000); suitability = try f.text("suitability", maximum: 1000)
        outcome = try f.text("outcome", maximum: 1000); semanticKey = try f.id("semantic_key")
        sources = try f.array("sources", minimum: 1, maximum: 24).map(PersonalizationEvidence.init)
        guard Set(sources).count == sources.count else { throw PersonalizationWireError.invalid }
        previewIDs = try f.ids("preview_ids", maximum: 8)
        deliverables = try f.array("deliverables", minimum: 1, maximum: 12).map { item in
            let d = try PersonalizationFields(item, exactly: ["title", "description"])
            return (try d.text("title", maximum: 160), try d.text("description", maximum: 600))
        }
        requirements = try f.array("requirements", maximum: 24).map(PersonalizationRequirement.init)
        missingInformation = try f.array("missing_information", maximum: 12).map { item in
            guard case .string(let text) = item, PersonalizationWire.validText(text, maximum: 400) else {
                throw PersonalizationWireError.invalid
            }
            return text
        }
        guard let readiness = Readiness(rawValue: try f.string("readiness")) else { throw PersonalizationWireError.invalid }
        self.readiness = readiness
        readinessReason = try f.category("readiness_reason")
        createdAt = try f.date("created_at"); expiresAt = try f.optionalDate("expires_at")
        relevance = try f.unit("relevance"); urgency = try f.unit("urgency"); usefulness = try f.unit("usefulness")
        guard case .object(let offer) = try f.raw("execution_offer"), case .string(let mode)? = offer["mode"] else {
            throw PersonalizationWireError.invalid
        }
        switch mode {
        case "user_authored", "unavailable":
            _ = try PersonalizationFields(try f.raw("execution_offer"), exactly: ["mode"])
        case "reviewed_template":
            let o = try PersonalizationFields(try f.raw("execution_offer"), exactly: ["mode", "template_id", "template_revision"])
            _ = try o.id("template_id"); _ = try o.id("template_revision")
        default: throw PersonalizationWireError.invalid
        }
        guard mode != "unavailable" || readiness == .blocked else { throw PersonalizationWireError.invalid }
        executionOffer = mode
        offlineDisplayAllowed = try f.bool("offline_display_allowed")
        generation = try PersonalizationGeneration(f)
    }
}

struct PersonalizationTombstone: Equatable {
    static let kinds: Set<String> = ["feed_edition", "feed_post", "idea_proposal", "coverage", "preview", "capability",
        "source", "record", "grant", "generation_status", "personalization_settings", "feedback_state"]
    let entityKind, id, revision, reason: String
    let removedAt: Date

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["entity_kind", "id", "revision", "reason", "removed_at"])
        entityKind = try f.choice("entity_kind", Self.kinds); id = try f.id("id"); revision = try f.id("revision")
        reason = try f.choice("reason", ["deleted", "revoked", "expired", "superseded", "disabled"])
        removedAt = try f.date("removed_at")
    }
}

struct PersonalizationGenerationStatus: Equatable {
    let id, revision, surface, phase, reason, outputClass: String
    let runID: String?
    let lastAttemptAt, lastSuccessAt, nextRunAt, retryAt: Date?

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["id", "revision", "surface", "phase", "run_id", "last_attempt_at",
            "last_success_at", "next_run_at", "retry_at", "reason", "output_class"])
        id = try f.id("id"); revision = try f.id("revision"); surface = try f.choice("surface", ["feed", "ideas"])
        phase = try f.choice("phase", ["idle", "waiting", "generating", "ready", "failed", "unavailable", "disabled"])
        runID = try f.optionalID("run_id"); lastAttemptAt = try f.optionalDate("last_attempt_at")
        lastSuccessAt = try f.optionalDate("last_success_at"); nextRunAt = try f.optionalDate("next_run_at")
        retryAt = try f.optionalDate("retry_at"); reason = try f.category("reason")
        outputClass = try f.choice("output_class", ["none", "diagnostic", "personalized"])
        // A ready phase requires personalized output; diagnostics never qualify.
        guard phase != "ready" || outputClass == "personalized" else { throw PersonalizationWireError.invalid }
    }
}

struct PersonalizationCapability: Equatable {
    let id, revision, category, providerID, reason, operationID, adapterID: String
    let configured, authorized, readOnly, available: Bool

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["id", "revision", "category", "provider_id", "configured",
            "authorized", "read_only", "available", "reason", "operation_id", "adapter_id"])
        id = try f.id("id"); revision = try f.id("revision"); category = try f.category("category")
        providerID = try f.id("provider_id"); configured = try f.bool("configured"); authorized = try f.bool("authorized")
        readOnly = try f.bool("read_only"); available = try f.bool("available"); reason = try f.category("reason")
        operationID = try f.id("operation_id"); adapterID = try f.id("adapter_id")
    }
}

struct PersonalizationCoverage: Equatable {
    let id, revision, category, status, reason: String
    let sourceID: String?

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["id", "revision", "category", "source_id", "exists", "configured",
            "authorized", "readable", "retrieved_count", "indexed_count", "contributed_count", "status", "reason",
            "checked_at", "last_success_at", "retry_at", "window_start", "window_end"])
        id = try f.id("id"); revision = try f.id("revision"); category = try f.category("category")
        sourceID = try f.optionalID("source_id")
        for key in ["exists", "configured", "authorized", "readable"] { _ = try f.optionalBool(key) }
        for key in ["retrieved_count", "indexed_count", "contributed_count"] { _ = try f.optionalInteger(key) }
        status = try f.choice("status", ["unchecked", "ready", "empty", "excluded", "unavailable", "partial",
                                         "transient_error", "permanent_error", "revoked", "expired"])
        reason = try f.category("reason"); _ = try f.date("checked_at")
        for key in ["last_success_at", "retry_at", "window_start", "window_end"] { _ = try f.optionalDate(key) }
    }
}

/// Previews are validated but never fetched or cached by this client.
struct PersonalizationPreview: Equatable {
    let id, revision: String
    let source: PersonalizationEvidence

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["id", "revision", "kind", "title", "source", "mime_type",
            "size_bytes", "event_start", "event_end", "timezone", "url", "artifact_id", "artifact_revision", "all_day",
            "event_state"])
        id = try f.id("id"); revision = try f.id("revision")
        let kind = try f.choice("kind", ["calendar", "document", "link", "image", "video", "audio"])
        _ = try f.text("title", maximum: 160); source = try PersonalizationEvidence(try f.raw("source"))
        _ = try f.optionalText("mime_type", maximum: 128); _ = try f.optionalInteger("size_bytes", maximum: 10_485_760)
        let start = try f.optionalDate("event_start"), end = try f.optionalDate("event_end")
        let zone = try f.optionalText("timezone", maximum: 64)
        if let url = try f.optionalText("url", maximum: 2048) {
            guard url.hasPrefix("https://") else { throw PersonalizationWireError.invalid }
        }
        let artifact = try f.optionalID("artifact_id"), artifactRevision = try f.optionalID("artifact_revision")
        let allDay = try f.bool("all_day")
        let state = try f.choice("event_state", ["not_applicable", "scheduled", "cancelled"])
        guard (artifact == nil) == (artifactRevision == nil) else { throw PersonalizationWireError.invalid }
        if kind == "calendar" {
            guard start != nil, end != nil, let zone, TimeZone(identifier: zone) != nil, state != "not_applicable" else {
                throw PersonalizationWireError.invalid
            }
        } else {
            guard start == nil, end == nil, zone == nil, state == "not_applicable", !allDay else {
                throw PersonalizationWireError.invalid
            }
        }
    }
}

struct PersonalizationFeedbackState: Equatable {
    let id, revision, artifactKind, artifactID, artifactRevision, reaction, interest: String
    let dismissed: Bool

    init(_ value: PersonalizationJSON) throws {
        let f = try PersonalizationFields(value, exactly: ["id", "revision", "artifact_kind", "artifact_id",
            "artifact_revision", "reaction", "dismissed", "interest"])
        id = try f.id("id"); revision = try f.id("revision")
        artifactKind = try f.choice("artifact_kind", ["feed_post", "idea_proposal"])
        artifactID = try f.id("artifact_id"); artifactRevision = try f.id("artifact_revision")
        reaction = try f.choice("reaction", ["none", "like", "love", "dislike"]); dismissed = try f.bool("dismissed")
        interest = try f.choice("interest", ["none", "accepted"])
        guard artifactKind != "feed_post" || interest == "none" else { throw PersonalizationWireError.invalid }
    }
}

enum PersonalizationEntity: Equatable {
    case edition(PersonalizationEdition)
    case post(PersonalizationPost)
    case proposal(PersonalizationProposal)
    case coverage(PersonalizationCoverage)
    case preview(PersonalizationPreview)
    case capability(PersonalizationCapability)
    case tombstone(PersonalizationTombstone)
    case status(PersonalizationGenerationStatus)
    case settings(PersonalizationSettings)
    case feedback(PersonalizationFeedbackState)

    /// Unknown entity kinds fail closed (ADR-072-B); unknown categories do not.
    init(kind: String, operation: String, entity: PersonalizationJSON) throws {
        switch (kind, operation) {
        case ("feed_edition", "upsert"): self = .edition(try PersonalizationEdition(entity))
        case ("feed_post", "upsert"): self = .post(try PersonalizationPost(entity))
        case ("idea_proposal", "upsert"): self = .proposal(try PersonalizationProposal(entity))
        case ("coverage", "upsert"): self = .coverage(try PersonalizationCoverage(entity))
        case ("preview", "upsert"): self = .preview(try PersonalizationPreview(entity))
        case ("capability", "upsert"): self = .capability(try PersonalizationCapability(entity))
        case ("tombstone", "remove"): self = .tombstone(try PersonalizationTombstone(entity))
        case ("generation_status", "upsert"): self = .status(try PersonalizationGenerationStatus(entity))
        case ("personalization_settings", "upsert"): self = .settings(try PersonalizationSettings(entity))
        case ("feedback_state", "upsert"): self = .feedback(try PersonalizationFeedbackState(entity))
        default: throw PersonalizationWireError.invalid
        }
    }
}

struct PersonalizationChange: Equatable {
    let sequence: Int64
    let transactionID: String
    let transactionEnd: Int64
    let entity: PersonalizationEntity
}

enum PersonalizationSyncMode: String { case snapshot, delta, history }

struct PersonalizationSyncPage: Equatable {
    let mode: PersonalizationSyncMode
    let baseWatermark, endWatermark, completeWatermark, pinnedWatermark: Int64
    let cursor: String?
    let snapshotID: String?
    let hasMore: Bool
    let changes: [PersonalizationChange]
    let generatedAt, leaseExpiresAt: Date
}

/// A verified page that could not be applied. Individually valid tombstones
/// in it are still verified hide fences and must be honoured.
struct PersonalizationPageFailure: Error {
    let error: PersonalizationWireError
    let fences: [PersonalizationTombstone]
}

extension PersonalizationSyncPage {
    static func decode(_ value: PersonalizationJSON) throws -> PersonalizationSyncPage {
        let f = try PersonalizationFields(value, exactly: ["mode", "base_watermark", "end_watermark", "cursor", "snapshot_id",
            "has_more", "changes", "generated_at", "lease_expires_at", "complete_watermark", "pinned_watermark"])
        guard let mode = PersonalizationSyncMode(rawValue: try f.string("mode")) else { throw PersonalizationWireError.invalid }
        let cursor: String? = f.isNull("cursor") ? nil : try {
            let text = try f.string("cursor")
            guard (1...1024).contains(text.unicodeScalars.count),
                  !text.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else {
                throw PersonalizationWireError.invalid
            }
            return text
        }()
        let rawChanges = try f.array("changes", maximum: PersonalizationWire.pageLimit)
        var changes: [PersonalizationChange] = []
        var fences: [PersonalizationTombstone] = []
        var failed = false
        for raw in rawChanges {
            do {
                let c = try PersonalizationFields(raw, exactly: ["sequence", "operation", "entity_kind", "entity",
                                                                 "transaction_id", "transaction_end_sequence"])
                let change = PersonalizationChange(sequence: try c.integer("sequence", minimum: 1),
                    transactionID: try c.id("transaction_id"),
                    transactionEnd: try c.integer("transaction_end_sequence", minimum: 1),
                    entity: try PersonalizationEntity(kind: try c.string("entity_kind"),
                                                      operation: try c.string("operation"), entity: try c.raw("entity")))
                if case .tombstone(let tombstone) = change.entity { fences.append(tombstone) }
                changes.append(change)
            } catch {
                failed = true
            }
        }
        if failed { throw PersonalizationPageFailure(error: .invalid, fences: fences) }
        do {
            return PersonalizationSyncPage(mode: mode, baseWatermark: try f.integer("base_watermark"),
                endWatermark: try f.integer("end_watermark"), completeWatermark: try f.integer("complete_watermark"),
                pinnedWatermark: try f.integer("pinned_watermark"), cursor: cursor,
                snapshotID: try f.optionalID("snapshot_id"), hasMore: try f.bool("has_more"), changes: changes,
                generatedAt: try f.date("generated_at"), leaseExpiresAt: try f.date("lease_expires_at"))
        } catch {
            throw PersonalizationPageFailure(error: .invalid, fences: fences)
        }
    }
}

// MARK: Cursor chain and transaction staging

/// Validates one bounded cursor chain and releases only complete committed
/// transactions, in sequence order. Tombstones are reported as hide fences as
/// soon as their page is verified, even while their transaction is staged.
struct PersonalizationSyncChain {
    struct Limits { let pages: Int; let bytes: Int; let seconds: TimeInterval }
    static let deltaLimits = Limits(pages: 16, bytes: 8 * 1024 * 1024, seconds: 120)
    static let snapshotLimits = Limits(pages: 200, bytes: 32 * 1024 * 1024, seconds: 300)

    let mode: PersonalizationSyncMode
    private(set) var nextBase: Int64
    private(set) var cursor: String?
    private(set) var finished = false
    private(set) var pinned: Int64?
    private(set) var complete: Int64
    private(set) var leaseSeconds: TimeInterval = 0
    /// Server time of the last verified page; pairs with the bootstrap expiry.
    private(set) var generatedAt: Date?
    private var snapshotID: String??
    private var lastSequence: Int64
    private var openTransaction: (id: String, end: Int64)?
    private var seenTransactions: Set<String> = []
    private var staged: [PersonalizationChange] = []
    private var pages = 0
    private var bytes = 0
    private let startedAt: TimeInterval
    private let limits: Limits

    init(mode: PersonalizationSyncMode, base: Int64, startedAt: TimeInterval) {
        self.mode = mode
        nextBase = base
        complete = base
        lastSequence = base
        self.startedAt = startedAt
        limits = mode == .snapshot ? Self.snapshotLimits : Self.deltaLimits
    }

    var request: [String: Any] {
        ["mode": mode.rawValue, "cursor": cursor.map { $0 as Any } ?? NSNull(),
         "base_watermark": NSNumber(value: nextBase), "limit": NSNumber(value: PersonalizationWire.pageLimit)]
    }

    /// Returns complete transactions released by this page, in order. Throws
    /// `resetRequired` when a delta exceeds staging caps, `invalid` otherwise.
    mutating func accept(_ page: PersonalizationSyncPage, byteCount: Int, now: TimeInterval) throws -> [[PersonalizationChange]] {
        guard !finished else { throw PersonalizationWireError.invalid }
        pages += 1
        bytes += byteCount
        if pages > limits.pages || bytes > limits.bytes || now - startedAt > limits.seconds {
            throw mode == .delta ? PersonalizationWireError.resetRequired : PersonalizationWireError.invalid
        }
        guard page.mode == mode, page.baseWatermark == nextBase,
              page.baseWatermark <= page.endWatermark, page.endWatermark <= page.pinnedWatermark,
              page.completeWatermark <= page.endWatermark, page.completeWatermark >= complete,
              pinned.map({ $0 == page.pinnedWatermark }) ?? true,
              snapshotID.map({ $0 == page.snapshotID }) ?? true,
              page.leaseExpiresAt > page.generatedAt,
              !page.hasMore || (page.cursor != nil && page.endWatermark > page.baseWatermark) else {
            throw PersonalizationWireError.invalid
        }
        pinned = page.pinnedWatermark
        snapshotID = .some(page.snapshotID)
        for change in page.changes {
            guard change.sequence > lastSequence, change.sequence <= page.endWatermark,
                  change.transactionEnd >= change.sequence, change.transactionEnd <= page.pinnedWatermark else {
                throw PersonalizationWireError.invalid
            }
            if let open = openTransaction, open.end >= change.sequence {
                // Still inside the open transaction: identity and end must match.
                guard open.id == change.transactionID, open.end == change.transactionEnd else {
                    throw PersonalizationWireError.invalid
                }
            } else {
                // A new transaction may only start after the previous one ended.
                guard !seenTransactions.contains(change.transactionID) else { throw PersonalizationWireError.invalid }
                seenTransactions.insert(change.transactionID)
                openTransaction = (change.transactionID, change.transactionEnd)
            }
            lastSequence = change.sequence
            staged.append(change)
        }
        // The complete watermark is a committed boundary: it cannot split an
        // open transaction whose members were already delivered.
        if let open = openTransaction, page.completeWatermark < open.end,
           staged.contains(where: { $0.transactionID == open.id && $0.sequence <= page.completeWatermark }) {
            throw PersonalizationWireError.invalid
        }
        complete = page.completeWatermark
        nextBase = page.endWatermark
        cursor = page.cursor
        // The chain's lease is the shortest signed lease of any of its pages.
        let pageLease = min(PersonalizationWire.maximumLeaseSeconds, page.leaseExpiresAt.timeIntervalSince(page.generatedAt))
        leaseSeconds = pages == 1 ? pageLease : min(leaseSeconds, pageLease)
        generatedAt = page.generatedAt
        var released: [[PersonalizationChange]] = []
        while let first = staged.first, first.transactionEnd <= complete {
            let members = staged.prefix { $0.transactionID == first.transactionID }
            released.append(Array(members))
            staged.removeFirst(members.count)
        }
        if !page.hasMore {
            guard page.endWatermark == page.completeWatermark, page.completeWatermark == page.pinnedWatermark,
                  staged.isEmpty else { throw PersonalizationWireError.invalid }
            finished = true
        }
        return released
    }
}

// MARK: Offline display lease

/// Bounded display lease (ADR-072 offline policy). Measured on the
/// continuous monotonic clock, which keeps counting while the app is
/// suspended or the device sleeps and cannot be moved by a wall-clock change.
/// It is never persisted: a relaunch or reboot has no lease until a fresh
/// verified bootstrap. Display only, never a remote-revocation guarantee.
struct PersonalizationLease: Equatable {
    /// Continuous monotonic deadline in seconds.
    let deadline: TimeInterval

    /// CLOCK_MONOTONIC_RAW includes sleep on Darwin; the ProcessInfo uptime
    /// (CLOCK_UPTIME_RAW) does not and would stretch a lease across sleep.
    static func continuousNow() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }

    /// Starts when the bootstrap request was sent (before any server time
    /// could be observed) and is bounded by the 15 minute maximum, the
    /// shortest signed page lease and the signed bootstrap expiry, the last
    /// two compared on the server's own clock. Nil means no display.
    static func grant(requestedAt: TimeInterval, pageSeconds: TimeInterval, bootstrapExpiry: Date,
                      lastGeneratedAt: Date?) -> PersonalizationLease? {
        guard let lastGeneratedAt, requestedAt.isFinite, pageSeconds.isFinite else { return nil }
        let seconds = min(PersonalizationWire.maximumLeaseSeconds, pageSeconds,
                          bootstrapExpiry.timeIntervalSince(lastGeneratedAt))
        guard seconds > 0 else { return nil }
        return PersonalizationLease(deadline: requestedAt + seconds)
    }

    func remaining(at now: TimeInterval) -> TimeInterval { max(0, deadline - now) }
    func current(at now: TimeInterval) -> Bool { now < deadline }
}

// MARK: In-memory projection (one composition owner for Feed and Ideas)

struct PersonalizationProjection {
    struct Versioned<T> { let value: T; let sequence: Int64 }

    /// Feed changes committed since the last delivery to the Feed store.
    struct FeedDelta: Equatable {
        var editions: Set<String> = []
        var posts: Set<String> = []
        var removedPosts: Set<String> = []
        var revokedSources: Set<String> = []
        var isEmpty: Bool { editions.isEmpty && posts.isEmpty && removedPosts.isEmpty && revokedSources.isEmpty }
    }

    static let maximumPosts = 500
    static let maximumProposals = 200
    static let maximumFences = 20_000

    let scope: PersonalizationScope
    private(set) var committed: Int64 = 0
    private(set) var synchronized = false
    var settings: PersonalizationSettings
    private(set) var editions: [String: Versioned<PersonalizationEdition>] = [:]
    private(set) var posts: [String: Versioned<PersonalizationPost>] = [:]
    private(set) var proposals: [String: Versioned<PersonalizationProposal>] = [:]
    private(set) var capabilities: [String: PersonalizationCapability] = [:]
    /// Current host feedback state per "kind:artifactID": the CAS base
    /// (previous_feedback_revision) and acked reaction/dismissed for the
    /// feedback outbox. Discussed is not on the wire; the outbox tracks it.
    private(set) var feedbackStates: [String: PersonalizationFeedbackState] = [:]
    private(set) var sourceCategories: [String: String] = [:]
    private(set) var feedStatus: PersonalizationGenerationStatus?
    private(set) var ideasStatus: PersonalizationGenerationStatus?
    /// Terminal removals in this epoch: "kind:id". Never resurrected.
    private(set) var removed: Set<String> = []
    private(set) var revokedSources: Set<String> = []
    private(set) var revokedGrants: Set<String> = []
    private(set) var removedRecords: Set<String> = []
    var feedDelta = FeedDelta()
    /// Set when the Feed store must purge and receive a full projection.
    var feedNeedsReset = true

    init(scope: PersonalizationScope, settings: PersonalizationSettings) {
        self.scope = scope
        self.settings = settings
    }

    var feedEnabled: Bool { settings.enabled && settings.feedEnabled }
    var ideasEnabled: Bool { settings.enabled && settings.ideasEnabled }

    private func cites(_ sources: [PersonalizationEvidence]) -> Bool {
        sources.contains { revokedSources.contains($0.sourceID) || revokedGrants.contains($0.grantID) ||
            removedRecords.contains($0.recordID) }
    }

    private mutating func removePost(_ id: String) {
        posts.removeValue(forKey: id)
        feedDelta.posts.remove(id)
        feedDelta.removedPosts.insert(id)
    }

    private mutating func sweepCitations() {
        for (id, post) in posts where cites(post.value.sources) { removePost(id) }
        for (id, proposal) in proposals where cites(proposal.value.sources) { proposals.removeValue(forKey: id) }
    }

    /// Hide fence: applied immediately, even before its transaction commits.
    mutating func hide(_ tombstone: PersonalizationTombstone) {
        let key = tombstone.entityKind + ":" + tombstone.id
        if removed.count < Self.maximumFences { removed.insert(key) }
        switch tombstone.entityKind {
        case "feed_post": removePost(tombstone.id)
        case "feed_edition":
            editions.removeValue(forKey: tombstone.id)
            feedDelta.editions.remove(tombstone.id)
            for (id, post) in posts where post.value.editionID == tombstone.id { removePost(id) }
        case "idea_proposal": proposals.removeValue(forKey: tombstone.id)
        case "source":
            revokedSources.insert(tombstone.id)
            feedDelta.revokedSources.insert(tombstone.id)
            sweepCitations()
        case "grant": revokedGrants.insert(tombstone.id); sweepCitations()
        case "record": removedRecords.insert(tombstone.id); sweepCitations()
        case "capability": capabilities.removeValue(forKey: tombstone.id)
        case "generation_status":
            if feedStatus?.id == tombstone.id { feedStatus = nil }
            if ideasStatus?.id == tombstone.id { ideasStatus = nil }
        case "personalization_settings":
            // Without authoritative settings nothing may be shown.
            settings = PersonalizationSettings(id: settings.id, revision: settings.revision, enabled: false,
                feedEnabled: false, ideasEnabled: false, excludedCategories: settings.excludedCategories)
        case "feedback_state":
            feedbackStates = feedbackStates.filter { $0.value.id != tombstone.id }
        default: break // coverage, preview: not retained here
        }
    }

    /// Applies one complete committed transaction.
    mutating func apply(_ transaction: [PersonalizationChange]) throws {
        guard let last = transaction.last, last.transactionEnd > committed else { throw PersonalizationWireError.invalid }
        for change in transaction {
            switch change.entity {
            case .tombstone(let tombstone): hide(tombstone)
            case .edition(let edition):
                guard !removed.contains("feed_edition:" + edition.id) else { continue }
                editions[edition.id] = Versioned(value: edition, sequence: change.sequence)
                feedDelta.editions.insert(edition.id)
            case .post(let post):
                guard !removed.contains("feed_post:" + post.id), !cites(post.sources) else { continue }
                posts[post.id] = Versioned(value: post, sequence: change.sequence)
                feedDelta.posts.insert(post.id)
                feedDelta.removedPosts.remove(post.id)
            case .proposal(let proposal):
                guard !removed.contains("idea_proposal:" + proposal.id), !cites(proposal.sources) else { continue }
                proposals[proposal.id] = Versioned(value: proposal, sequence: change.sequence)
            case .capability(let capability):
                guard !removed.contains("capability:" + capability.id) else { continue }
                capabilities[capability.id] = capability
            case .coverage(let coverage):
                if let source = coverage.sourceID { sourceCategories[source] = coverage.category }
            case .status(let status):
                if status.surface == "feed" { feedStatus = status } else { ideasStatus = status }
            case .settings(let value): settings = value
            case .preview: break
            case .feedback(let state):
                feedbackStates[state.artifactKind + ":" + state.artifactID] = state
            }
        }
        // A post must belong to a known edition in the same committed state.
        for (id, post) in posts where editions[post.value.editionID] == nil { removePost(id) }
        trim()
        committed = last.transactionEnd
    }

    /// Client cache bound (500 posts / 200 proposals): evict oldest content
    /// only. Eviction is local capacity, never a host deletion signal.
    private mutating func trim() {
        if posts.count > Self.maximumPosts {
            for (id, _) in posts.sorted(by: { $0.value.sequence < $1.value.sequence }).prefix(posts.count - Self.maximumPosts) {
                posts.removeValue(forKey: id)
                feedDelta.posts.remove(id)
            }
            feedNeedsReset = true
        }
        if proposals.count > Self.maximumProposals {
            for (id, _) in proposals.sorted(by: { $0.value.sequence < $1.value.sequence })
                .prefix(proposals.count - Self.maximumProposals) { proposals.removeValue(forKey: id) }
        }
    }

    mutating func finish(at watermark: Int64) throws {
        guard watermark >= committed else { throw PersonalizationWireError.invalid }
        committed = watermark
        synchronized = true
    }
}
// END PersonalizationWireCore

// MARK: Verified enrollment (ADR-072-A)

// BEGIN PersonalizationEnrollmentRecordCore
// Pure (Foundation only, plus CocoSettingsScope/StoredHermesServer fields) so
// probes/personalization-pairing can compile it verbatim with small stubs.

/// Local record written only by the verified local-administrator pairing
/// flow. This client never creates, migrates or guesses one: without a
/// record for the exact server, install and profile, personalization stays off.
struct PersonalizationEnrollmentRecord: Codable, Equatable {
    let version: Int
    let serverInstallID: String
    let serverAddress: String
    let hermesProfile: String
    /// Plugin mount supplied by the verified enrollment; never derived here.
    let endpoint: String
    let enrollmentID: String
    let installationID: String
    let principalID: String
    let profileID: String
    let scopeID: String
    let installationPublicKey: String // pinned, base64url of 32 bytes
    let devicePublicKey: String       // base64url of 32 bytes
    let routes: [String]
    let expiresAt: String
}

struct PersonalizationVerifiedEnrollment: Equatable {
    let audience: PersonalizationAudience
    let endpoint: URL
    let devicePublicKey: Data
    let routes: Set<String>
    let expiresAt: Date

    func url(for route: String) -> URL? {
        guard routes.contains(route), let url = URL(string: endpoint.absoluteString + route),
              url.path == endpoint.path + route, url.query == nil, url.fragment == nil,
              url.host == endpoint.host, url.port == endpoint.port else { return nil }
        return url
    }
}

extension PersonalizationEnrollmentRecord {
    static let maximumLifetime: TimeInterval = 90 * 86_400

    /// Strict validation against the exact current Coco scope. Any mismatch,
    /// expiry, unsafe endpoint or malformed key yields no enrollment at all.
    func verified(for scope: CocoSettingsScope, now: Date) -> PersonalizationVerifiedEnrollment? {
        guard version == 1, let install = scope.server.installID, !install.isEmpty,
              serverInstallID == install, serverAddress == scope.server.address, hermesProfile == scope.profile,
              [enrollmentID, installationID, principalID, profileID, scopeID].allSatisfy(PersonalizationWire.validID),
              let installationKey = PersonalizationWire.decodeBase64url(installationPublicKey, size: 32),
              let deviceKey = PersonalizationWire.decodeBase64url(devicePublicKey, size: 32),
              installationKey != deviceKey,
              Set(routes).count == routes.count, Set(routes).isSubset(of: PersonalizationWire.dataRoutes),
              routes.contains("/v1/bootstrap"), routes.contains("/v1/sync"),
              let expiry = PersonalizationWire.date(expiresAt), expiry > now,
              expiry <= now.addingTimeInterval(Self.maximumLifetime),
              let url = Self.endpointURL(endpoint, serverAddress: scope.server.address) else { return nil }
        return PersonalizationVerifiedEnrollment(audience: PersonalizationAudience(enrollmentID: enrollmentID,
            installationID: installationID, principalID: principalID, profileID: profileID, scopeID: scopeID,
            installationPublicKey: installationKey), endpoint: url, devicePublicKey: deviceKey,
            routes: Set(routes), expiresAt: expiry)
    }

    /// The one endpoint rule, shared by `verified` and the pairing invitation
    /// check: https on both sides, the same host and port as the saved server
    /// (an omitted port is the scheme default), no credentials, query,
    /// fragment, trailing or empty/dot path segments.
    static func endpointURL(_ endpoint: String, serverAddress: String) -> URL? {
        let serverText = serverAddress.contains("://") ? serverAddress : "https://" + serverAddress
        guard let server = URLComponents(string: serverText),
              let components = URLComponents(string: endpoint),
              components.scheme == "https", server.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, host.lowercased() == server.host?.lowercased(),
              components.port == (server.port ?? 443) || (components.port ?? 443) == (server.port ?? 443),
              components.query == nil, components.fragment == nil,
              !components.path.hasSuffix("/"), !components.path.contains("//"),
              !components.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let url = components.url, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
// END PersonalizationEnrollmentRecordCore

@MainActor
protocol PersonalizationEnrollmentSource {
    func record(for scope: CocoSettingsScope) -> PersonalizationEnrollmentRecord?
    /// Signs with the device key; nil when the key is absent or does not match
    /// the enrolled public key.
    func signer(for enrollment: PersonalizationVerifiedEnrollment) -> ((Data) throws -> Data)?
}

/// Read-only Keychain lookup (this device only, never synchronized). The
/// device private key never leaves the Keychain item it was enrolled with.
struct PersonalizationKeychainEnrollments: PersonalizationEnrollmentSource {
    static func recordKey(server: StoredHermesServer, profile: String) -> String? {
        PersonalizationPairingStore.recordKey(serverInstallID: server.installID, serverAddress: server.address,
                                              profile: profile)
    }

    static func deviceKeyName(_ enrollmentID: String) -> String { PersonalizationPairingStore.deviceKeyName(enrollmentID) }

    func record(for scope: CocoSettingsScope) -> PersonalizationEnrollmentRecord? {
        guard let key = Self.recordKey(server: scope.server, profile: scope.profile),
              let text = Keychain.string(forKey: key), text.utf8.count <= 16 * 1024 else { return nil }
        return try? JSONDecoder().decode(PersonalizationEnrollmentRecord.self, from: Data(text.utf8))
    }

    func signer(for enrollment: PersonalizationVerifiedEnrollment) -> ((Data) throws -> Data)? {
        guard let text = Keychain.string(forKey: Self.deviceKeyName(enrollment.audience.enrollmentID)),
              let raw = PersonalizationWire.decodeBase64url(text, size: 32),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw),
              key.publicKey.rawRepresentation == enrollment.devicePublicKey else { return nil }
        return { try key.signature(for: $0) }
    }

    /// Local purge on reset/unlink. Removing a record never contacts the host.
    static func remove(server: StoredHermesServer, profile: String, enrollmentID: String?) {
        if let key = recordKey(server: server, profile: profile) { Keychain.set(nil, forKey: key) }
        if let enrollmentID { Keychain.set(nil, forKey: deviceKeyName(enrollmentID)) }
    }
}

// MARK: Offline pairing (docs/personalization-pairing.md)

// BEGIN PersonalizationPairingCore
// Device side of the offline local-administrator pairing exchange. Pure
// Foundation + CryptoKit (plus the two cores above) so the probe in
// probes/personalization-pairing compiles it verbatim against the host's
// Python ceremony. Nothing here touches the network, the Keychain or the UI.

enum PersonalizationPairingError: Error, Equatable {
    /// Not an exact v1 pairing message (shape, type, size, key set, encoding).
    case malformed
    /// A signature did not verify with the pinned installation key.
    case signature
    /// Profile, endpoint, routes or server do not match this exact scope.
    case scopeMismatch
    /// Invitation or pending key expired, or the clock is not plausible.
    case expired
    /// The ceremony already ended (failure, cancel, expiry or completion).
    case ended
    /// The Keychain write failed. `rolledBack` is false only when restoring
    /// the previous state also failed.
    case storage(rolledBack: Bool)
}

/// The saved server and profile the pairing is for. Client-only: the host
/// never supplies these.
struct PersonalizationPairingContext: Equatable {
    let serverInstallID: String
    let serverAddress: String
    let profile: String
}

/// A verified invitation. Its installation key is pinned only because it
/// arrived through a camera scan of the administrator's screen.
struct PersonalizationPairingInvitation: Equatable {
    let pairingID: String
    let challenge: String
    let installationID: String
    let principalID: String
    let profileID: String
    let scopeID: String
    let authorizationEpoch: Int64
    let installationPublicKey: String
    let installationKey: Data
    let hermesProfile: String
    let endpoint: String
    let routes: [String]
    let issuedAt: String
    let expiresAt: String
    let enrollmentExpiresAt: String
    let issued: Date
    let expires: Date
    let enrollmentExpires: Date
    /// Lowercase hex SHA-256 of the exact invitation transcript.
    let digest: String
}

enum PersonalizationPairing {
    enum InvitationMode { case offline, dashboard }

    static let maxMessageBytes = 4096
    static let maximumTTL: TimeInterval = 300
    static let requiredRoutes: Set<String> = ["/v1/bootstrap", "/v1/sync"]
    static let invitationKeys: Set<String> = ["kind", "version", "pairing_id", "challenge", "installation_id",
        "principal_id", "profile_id", "scope_id", "authorization_epoch", "installation_public_key", "hermes_profile",
        "endpoint", "routes", "issued_at", "expires_at", "enrollment_expires_at", "signature"]
    static let receiptKeys: Set<String> = ["enrollment_id", "kind", "pairing_id", "signature", "version"]
    static let crockford = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// UTF-8 lines joined with LF, with a final LF.
    static func transcript(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }

    static func invitationTranscript(pairingID: String, challenge: String, installationID: String, principalID: String,
                                     profileID: String, scopeID: String, authorizationEpoch: Int64,
                                     installationPublicKey: String, hermesProfile: String, endpoint: String,
                                     routes: [String], issuedAt: String, expiresAt: String,
                                     enrollmentExpiresAt: String, mode: InvitationMode = .offline) -> Data {
        let domain = mode == .dashboard ? "COCO-DASHBOARD-PAIRING-INVITATION-V1" : "COCO-PAIRING-INVITATION-V1"
        return transcript([domain, pairingID, challenge, installationID, principalID, profileID, scopeID,
                    String(authorizationEpoch), installationPublicKey, hermesProfile, endpoint,
                    routes.joined(separator: ","), issuedAt, expiresAt, enrollmentExpiresAt])
    }

    static func proofTranscript(digest: String, devicePublicKey: String) -> Data {
        transcript(["COCO-PAIRING-PROOF-V1", digest, devicePublicKey])
    }

    static func receiptTranscript(digest: String, devicePublicKey: String, enrollmentID: String) -> Data {
        transcript(["COCO-PAIRING-RECEIPT-V1", digest, devicePublicKey, enrollmentID])
    }

    /// 60 bits of SHA-256 over the SAS transcript as 12 Crockford characters.
    static func comparisonCode(digest: String, devicePublicKey: String) -> String {
        let hash = Array(SHA256.hash(data: transcript(["COCO-PAIRING-SAS-V1", digest, devicePublicKey])))
        let value = hash[0..<8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } >> 4
        return String((0..<12).map { crockford[Int((value >> UInt64(5 * (11 - $0))) & 31)] })
    }

    /// `XXXX-XXXX-XXXX` for display only.
    static func displayCode(_ code: String) -> String {
        let c = Array(code)
        guard c.count == 12 else { return code }
        return String(c[0..<4]) + "-" + String(c[4..<8]) + "-" + String(c[8..<12])
    }

    static func validPairingID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// Ascending by bytes, unique, data routes only, bootstrap and sync present.
    static func validRoutes(_ routes: [String]) -> Bool {
        guard Set(routes).count == routes.count, Set(routes).isSubset(of: PersonalizationWire.dataRoutes),
              requiredRoutes.isSubset(of: Set(routes)) else { return false }
        return zip(routes, routes.dropFirst()).allSatisfy { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
    }

    private static func object(_ data: Data, keys: Set<String>, kind: String) throws -> PersonalizationFields {
        guard (1...maxMessageBytes).contains(data.count),
              let json = try? PersonalizationJSONParser.parse(data),
              let fields = try? PersonalizationFields(json, exactly: keys),
              (try? fields.string("kind")) == kind,
              (try? fields.integer("version", minimum: 1, maximum: 1)) == 1 else {
            throw PersonalizationPairingError.malformed
        }
        return fields
    }

    /// Every device check from the pairing document, before any key exists.
    /// `knownDeviceKeys` are the raw public keys of earlier enrollments.
    static func verifyInvitation(_ data: Data, context: PersonalizationPairingContext, knownDeviceKeys: [Data],
                                 now: Date, mode: InvitationMode = .offline) throws -> PersonalizationPairingInvitation {
        let kind = mode == .dashboard ? "coco_dashboard_pairing_invitation" : "coco_pairing_invitation"
        let fields = try object(data, keys: invitationKeys, kind: kind)
        let pairingID: String, challenge: String, installationID: String, principalID: String, profileID: String,
            scopeID: String, epoch: Int64, installationPublicKey: String, hermesProfile: String, endpoint: String,
            routes: [String], issuedAt: String, expiresAt: String, enrollmentExpiresAt: String, signature: String
        do {
            pairingID = try fields.string("pairing_id")
            challenge = try fields.string("challenge")
            installationID = try fields.id("installation_id")
            principalID = try fields.id("principal_id")
            profileID = try fields.id("profile_id")
            scopeID = try fields.id("scope_id")
            epoch = try fields.integer("authorization_epoch", minimum: 1)
            installationPublicKey = try fields.string("installation_public_key")
            hermesProfile = try fields.id("hermes_profile")
            endpoint = try fields.string("endpoint")
            guard case .array(let items)? = fields.values["routes"] else { throw PersonalizationPairingError.malformed }
            routes = try items.map { item -> String in
                guard case .string(let route) = item else { throw PersonalizationPairingError.malformed }
                return route
            }
            issuedAt = try fields.string("issued_at")
            expiresAt = try fields.string("expires_at")
            enrollmentExpiresAt = try fields.string("enrollment_expires_at")
            signature = try fields.string("signature")
        } catch {
            throw PersonalizationPairingError.malformed
        }
        guard validPairingID(pairingID), PersonalizationWire.decodeBase64url(challenge, size: 32) != nil,
              let installationKey = PersonalizationWire.decodeBase64url(installationPublicKey, size: 32),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: installationKey),
              let signatureBytes = PersonalizationWire.decodeBase64url(signature, size: 64),
              let issued = PersonalizationWire.date(issuedAt), let expires = PersonalizationWire.date(expiresAt),
              let enrollmentExpires = PersonalizationWire.date(enrollmentExpiresAt) else {
            throw PersonalizationPairingError.malformed
        }
        let signed = invitationTranscript(pairingID: pairingID, challenge: challenge, installationID: installationID,
            principalID: principalID, profileID: profileID, scopeID: scopeID, authorizationEpoch: epoch,
            installationPublicKey: installationPublicKey, hermesProfile: hermesProfile, endpoint: endpoint,
            routes: routes, issuedAt: issuedAt, expiresAt: expiresAt, enrollmentExpiresAt: enrollmentExpiresAt, mode: mode)
        guard publicKey.isValidSignature(signatureBytes, for: signed) else { throw PersonalizationPairingError.signature }
        guard hermesProfile == context.profile, !context.serverInstallID.isEmpty,
              PersonalizationEnrollmentRecord.endpointURL(endpoint, serverAddress: context.serverAddress) != nil,
              validRoutes(routes), !knownDeviceKeys.contains(installationKey) else {
            throw PersonalizationPairingError.scopeMismatch
        }
        if mode == .dashboard {
            guard installationID == context.serverInstallID, profileID == context.profile,
                  URLComponents(string: endpoint)?.percentEncodedPath == "/api/plugins/coco-personalization",
                  ([["/v1/bootstrap", "/v1/sync"], ["/v1/bootstrap", "/v1/settings", "/v1/sync"]]
                    .contains(routes)) else {
                throw PersonalizationPairingError.scopeMismatch
            }
        }
        guard issued < expires, expires <= issued.addingTimeInterval(maximumTTL), now < expires,
              mode == .offline || (issued <= now && expires <= enrollmentExpires),
              enrollmentExpires > now,
              enrollmentExpires <= now.addingTimeInterval(PersonalizationEnrollmentRecord.maximumLifetime),
              enrollmentExpires <= issued.addingTimeInterval(PersonalizationEnrollmentRecord.maximumLifetime) else {
            throw PersonalizationPairingError.expired
        }
        return PersonalizationPairingInvitation(pairingID: pairingID, challenge: challenge,
            installationID: installationID, principalID: principalID, profileID: profileID, scopeID: scopeID,
            authorizationEpoch: epoch, installationPublicKey: installationPublicKey, installationKey: installationKey,
            hermesProfile: hermesProfile, endpoint: endpoint, routes: routes, issuedAt: issuedAt, expiresAt: expiresAt,
            enrollmentExpiresAt: enrollmentExpiresAt, issued: issued, expires: expires,
            enrollmentExpires: enrollmentExpires, digest: PersonalizationWire.sha256Hex(signed))
    }
}

/// The verified receipt's result: the exact record to persist and the raw
/// private key (base64url, 32 bytes). Hand it straight to
/// `PersonalizationPairingStore.commit` and drop it.
struct PersonalizationPairingCompletion {
    let record: PersonalizationEnrollmentRecord
    let privateKey: String
}

/// One pairing attempt on the device. The private key exists only in this
/// object's memory until a receipt verifies, and is dropped on any failure,
/// cancel, expiry or completion. A session never restarts.
final class PersonalizationPairingSession {
    enum State: Equatable { case responded, completed, ended }

    let context: PersonalizationPairingContext
    let invitation: PersonalizationPairingInvitation
    let devicePublicKey: String
    /// The exact response message to send to the host over any channel.
    let response: Data
    /// The 12-character comparison code the administrator types on the host.
    var code: String { PersonalizationPairing.comparisonCode(digest: invitation.digest, devicePublicKey: devicePublicKey) }
    /// Continuous-clock deadline (seconds), capped by the invitation TTL.
    let deadline: TimeInterval
    private(set) var state: State
    private var privateKey: Curve25519.Signing.PrivateKey?

    /// Starts from the exact bytes of a camera-scanned invitation. Never pass
    /// bytes from the network, a paste, a file or an earlier connection.
    init(scannedInvitation data: Data, context: PersonalizationPairingContext, knownDeviceKeys: [Data], now: Date,
         uptime: TimeInterval, mode: PersonalizationPairing.InvitationMode = .offline, makeKey: () -> Curve25519.Signing.PrivateKey = { Curve25519.Signing.PrivateKey() }) throws {
        let invitation = try PersonalizationPairing.verifyInvitation(data, context: context,
                                                                     knownDeviceKeys: knownDeviceKeys, now: now, mode: mode)
        let key = makeKey()
        let raw = key.publicKey.rawRepresentation
        // A fresh key, never one already enrolled, never the host's own key.
        guard raw != invitation.installationKey, !knownDeviceKeys.contains(raw), uptime.isFinite else {
            throw PersonalizationPairingError.scopeMismatch
        }
        let devicePublicKey = PersonalizationWire.base64url(raw)
        let proof = try key.signature(for: PersonalizationPairing.proofTranscript(digest: invitation.digest,
                                                                                    devicePublicKey: devicePublicKey))
        let response = "{\"kind\":\"coco_pairing_response\",\"version\":1,\"pairing_id\":\"\(invitation.pairingID)\","
            + "\"device_public_key\":\"\(devicePublicKey)\",\"signature\":\"\(PersonalizationWire.base64url(proof))\"}"
        self.context = context
        self.invitation = invitation
        self.devicePublicKey = devicePublicKey
        self.response = Data(response.utf8)
        self.deadline = uptime + min(PersonalizationPairing.maximumTTL, invitation.expires.timeIntervalSince(now))
        self.privateKey = key
        self.state = .responded
    }

    func isLive(now: Date, uptime: TimeInterval) -> Bool {
        state == .responded && privateKey != nil && uptime < deadline && now < invitation.expires
    }

    func remaining(uptime: TimeInterval) -> TimeInterval { max(0, deadline - uptime) }

    /// Drops the pending key for good.
    func cancel() {
        if state == .responded { state = .ended }
        privateKey = nil
    }



    /// Verifies the host receipt with the pinned installation key. Any failure
    /// ends the session; success hands the key out exactly once. Both
    /// transports use the same receipt and the original scanned invitation.
    func acceptReceipt(_ data: Data, now: Date, uptime: TimeInterval) throws -> PersonalizationPairingCompletion {
        guard state == .responded, let key = privateKey else { throw PersonalizationPairingError.ended }
        guard isLive(now: now, uptime: uptime) else { cancel(); throw PersonalizationPairingError.expired }
        do {
            let fields = try PersonalizationPairing.object(receipt: data)
            guard let pairingID = try? fields.string("pairing_id"), let enrollmentID = try? fields.id("enrollment_id"),
                  let text = try? fields.string("signature"),
                  let signature = PersonalizationWire.decodeBase64url(text, size: 64) else {
                throw PersonalizationPairingError.malformed
            }
            let record = try PersonalizationPairing.verifyReceipt(invitation: invitation,
                pairingID: pairingID, enrollmentID: enrollmentID, signature: signature,
                devicePublicKey: devicePublicKey, context: context, now: now)
            privateKey = nil
            state = .completed
            return PersonalizationPairingCompletion(record: record,
                                                      privateKey: PersonalizationWire.base64url(key.rawRepresentation))
        } catch let error as PersonalizationPairingError {
            cancel()
            throw error
        } catch {
            cancel()
            throw PersonalizationPairingError.malformed
        }
    }
}

extension PersonalizationPairing {
    /// Shared receipt check: pairing ID, installation-key signature over the
    /// receipt transcript, scope/endpoint/routes/expiry, then the exact record
    /// to persist. No receipt field provides its own trust anchor.
    fileprivate static func verifyReceipt(invitation: PersonalizationPairingInvitation,
                                        pairingID: String, enrollmentID: String, signature: Data,
                                        devicePublicKey: String, context: PersonalizationPairingContext,
                                        now: Date) throws -> PersonalizationEnrollmentRecord {
        guard pairingID == invitation.pairingID,
              let deviceKeyData = PersonalizationWire.decodeBase64url(devicePublicKey, size: 32),
              invitation.installationKey != deviceKeyData else {
            throw PersonalizationPairingError.scopeMismatch
        }
        let pinned = try Curve25519.Signing.PublicKey(rawRepresentation: invitation.installationKey)
        let signed = receiptTranscript(digest: invitation.digest, devicePublicKey: devicePublicKey,
                                      enrollmentID: enrollmentID)
        guard pinned.isValidSignature(signature, for: signed) else {
            throw PersonalizationPairingError.signature
        }
        let i = invitation
        guard i.hermesProfile == context.profile, !context.serverInstallID.isEmpty,
              PersonalizationEnrollmentRecord.endpointURL(i.endpoint, serverAddress: context.serverAddress) != nil,
              validRoutes(i.routes),
              let expires = PersonalizationWire.date(i.enrollmentExpiresAt),
              expires > now, expires <= now.addingTimeInterval(PersonalizationEnrollmentRecord.maximumLifetime) else {
            throw PersonalizationPairingError.scopeMismatch
        }
        return PersonalizationEnrollmentRecord(version: 1, serverInstallID: context.serverInstallID,
            serverAddress: context.serverAddress, hermesProfile: i.hermesProfile, endpoint: i.endpoint,
            enrollmentID: enrollmentID, installationID: i.installationID, principalID: i.principalID,
            profileID: i.profileID, scopeID: i.scopeID, installationPublicKey: i.installationPublicKey,
            devicePublicKey: devicePublicKey, routes: i.routes, expiresAt: i.enrollmentExpiresAt)
    }
}

extension PersonalizationPairing {
    fileprivate static func object(receipt data: Data) throws -> PersonalizationFields {
        try object(data, keys: receiptKeys, kind: "coco_pairing_receipt")
    }
}

/// Minimal secure-store port so the commit and rollback order is testable.
/// The app implementation is the this-device-only, never-synchronized Keychain.
protocol PersonalizationPairingVault {
    /// nil when absent; throws when present but unreadable (e.g. locked).
    func read(_ key: String) throws -> String?
    func write(_ value: String, for key: String) -> Bool
    func delete(_ key: String) -> Bool
}

enum PersonalizationPairingStore {
    static func recordKey(serverInstallID: String?, serverAddress: String, profile: String) -> String? {
        guard let install = serverInstallID, !install.isEmpty else { return nil }
        let digest = PersonalizationWire.sha256Hex(Data([install, serverAddress, profile].joined(separator: "\n").utf8))
        return "coco.personalization.enrollment." + digest.prefix(32)
    }

    static func deviceKeyName(_ enrollmentID: String) -> String { "coco.personalization.device-key." + enrollmentID }

    struct Outcome: Equatable {
        let recordKey: String
        /// Enrollment replaced for the same server and profile, if any.
        let replacedEnrollmentID: String?
        /// False when the replaced enrollment's device key could not be removed.
        let retiredPreviousKey: Bool
    }

    /// Writes the device key, then the record, then reads both back. Any
    /// failure removes the new key and restores the previous record exactly,
    /// so a failed pairing never leaves a half enrollment or loses the old one.
    static func commit(_ completion: PersonalizationPairingCompletion,
                       vault: PersonalizationPairingVault) throws -> Outcome {
        let record = completion.record
        guard let recordKey = recordKey(serverInstallID: record.serverInstallID, serverAddress: record.serverAddress,
                                        profile: record.hermesProfile),
              PersonalizationWire.validID(record.enrollmentID),
              let raw = PersonalizationWire.decodeBase64url(completion.privateKey, size: 32),
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw),
              PersonalizationWire.base64url(key.publicKey.rawRepresentation) == record.devicePublicKey else {
            throw PersonalizationPairingError.storage(rolledBack: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record), let recordText = String(data: data, encoding: .utf8),
              data.count <= 16 * 1024 else { throw PersonalizationPairingError.storage(rolledBack: true) }
        let deviceKey = deviceKeyName(record.enrollmentID)
        let previousText: String?
        do {
            previousText = try vault.read(recordKey)
            // Never overwrite an existing key: a reused enrollment ID is refused.
            guard try vault.read(deviceKey) == nil else { throw PersonalizationPairingError.storage(rolledBack: true) }
        } catch {
            throw PersonalizationPairingError.storage(rolledBack: true)
        }
        let previous = previousText.flatMap { try? JSONDecoder().decode(PersonalizationEnrollmentRecord.self,
                                                                         from: Data($0.utf8)) }
        guard previous?.enrollmentID != record.enrollmentID else {
            throw PersonalizationPairingError.storage(rolledBack: true)
        }
        func absent(_ key: String) -> Bool { do { return try vault.read(key) == nil } catch { return false } }
        func rollback() -> Bool {
            let keyGone = vault.delete(deviceKey) || absent(deviceKey)
            let restored = previousText.map { vault.write($0, for: recordKey) || (try? vault.read(recordKey)) == $0 }
                ?? (vault.delete(recordKey) || absent(recordKey))
            return keyGone && restored
        }
        guard vault.write(completion.privateKey, for: deviceKey) else {
            throw PersonalizationPairingError.storage(rolledBack: vault.delete(deviceKey) || absent(deviceKey))
        }
        guard vault.write(recordText, for: recordKey),
              (try? vault.read(deviceKey)) == completion.privateKey,
              (try? vault.read(recordKey)) == recordText else {
            throw PersonalizationPairingError.storage(rolledBack: rollback())
        }
        var retired = true
        if let old = previous?.enrollmentID, PersonalizationWire.validID(old) {
            retired = vault.delete(deviceKeyName(old))
        }
        return Outcome(recordKey: recordKey, replacedEnrollmentID: previous?.enrollmentID, retiredPreviousKey: retired)
    }
}
// END PersonalizationPairingCore

/// Keychain port for pairing: the same this-device-only, never-synchronized
/// generic-password items `PersonalizationKeychainEnrollments` reads. Call it
/// off the main actor; every SecItem call is a blocking IPC round trip.
struct PersonalizationKeychainPairingVault: PersonalizationPairingVault {
    func read(_ key: String) throws -> String? { try Keychain.checkedString(forKey: key) }
    func write(_ value: String, for key: String) -> Bool { Keychain.set(value, forKey: key) }
    func delete(_ key: String) -> Bool { Keychain.set(nil, forKey: key) }
}

/// Tells live sync coordinators that a verified pairing or local unlink
/// changed the Keychain, so none keeps a cached record or projection.
@MainActor
enum PersonalizationEnrollmentChanges {
    private final class Observer {
        weak var coordinator: PersonalizationSyncCoordinator?
        init(_ coordinator: PersonalizationSyncCoordinator) { self.coordinator = coordinator }
    }
    private static var observers: [Observer] = []

    static func register(_ coordinator: PersonalizationSyncCoordinator) {
        observers.removeAll { $0.coordinator == nil || $0.coordinator === coordinator }
        observers.append(Observer(coordinator))
    }

    static func publish() {
        observers.removeAll { $0.coordinator == nil }
        for observer in observers { observer.coordinator?.invalidateEnrollments() }
    }
}

// MARK: Transport

struct PersonalizationHTTPResponse {
    let status: Int
    let cacheControl: String?
    let epoch: String?
    let signature: String?
    let body: Data
}

protocol PersonalizationTransport {
    @MainActor func post(_ url: URL, headers: [(String, String)], body: Data, scope: CocoSettingsScope,
                         connection: HermesConnection) async throws -> PersonalizationHTTPResponse
}

/// The dashboard owns the ephemeral HTTPS session. Never follow redirects.
final class PersonalizationURLSessionTransport: NSObject, PersonalizationTransport, URLSessionTaskDelegate,
    @unchecked Sendable {

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    /// System TLS evaluation only; never supply a password, client
    /// certificate or other credential to whoever challenges.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    @MainActor func post(_ url: URL, headers: [(String, String)], body: Data, scope: CocoSettingsScope,
                         connection: HermesConnection) async throws -> PersonalizationHTTPResponse {
        let (data, http) = try await connection.personalizationRead(url, scope: scope, headers: headers,
                                                                   body: body, delegate: self)
        return PersonalizationHTTPResponse(status: http.statusCode,
            cacheControl: http.value(forHTTPHeaderField: "Cache-Control"),
            epoch: http.value(forHTTPHeaderField: "X-Coco-Response-Epoch"),
            signature: http.value(forHTTPHeaderField: "X-Coco-Response-Signature"), body: data)
    }
}

/// Verified hide fences from a page that otherwise failed. The Feed store
/// persists the removals without advancing its watermark, then handles `failure`.
struct FeedHostHideFence: Error {
    let page: FeedHostPage
    let failure: FeedHostClientError
}

/// Durable, owner-scoped feedback outbox: the production transport behind
/// FeedInteractionSink. Pure state machine (no I/O) so encoding,
/// idempotency, offline replay and scope isolation are unit-testable;
/// the coordinator owns persistence and the signed send.
///
/// Semantics (settled product rules): like = show more, delete/dismiss =
/// show less, Discuss is the strongest signal, clear/restore removes the
/// influence. Reading/dwell is never recorded. Intents carry desired
/// state; the outbox diffs it against the last admitted desired state and
/// queues host action events FIFO. Each event keeps a fixed event_id and
/// occurred_at, so an offline replay after a crash re-sends the identical
/// payload and the host ledger answers applied=false instead of applying
/// twice. previous_feedback_revision is filled at send time from the last
/// ack or synced feedback_state (CAS); if that refresh changes the
/// payload of an event the host never recorded, reuse is still safe, and
/// if the host did record it, the refreshed feedback_state shows the
/// desired state already holds and the event is dropped as satisfied.
struct FeedFeedbackOutbox: Codable, Equatable {
    struct Event: Codable, Equatable {
        var eventID: String
        var artifactID: String
        var artifactRevision: String
        var action: String
        var occurredAt: Date
        var attempts: Int = 0
        /// Nil in queues written before ideas shared this transport.
        var artifactKind: String? = nil
    }
    struct Desired: Codable, Equatable {
        var reaction: String? = nil
        var dismissed: Bool = false
        var discussed: Bool = false
        var accepted: Bool? = nil
    }
    struct Known: Codable, Equatable {
        var revision: String? = nil
        var reaction: String = "none"
        var dismissed: Bool = false
    }

    static let maxQueued = 200
    static let maxTracked = 1000
    static let actions: Set<String> = ["like", "dislike", "clear_reaction",
                                       "dismiss", "restore", "discuss", "accept"]
    static let artifactKinds: Set<String> = ["feed_post", "idea_proposal"]

    /// Server/install/profile/enrollment/scope identity. A queue created
    /// under one binding is never sent under another.
    var binding: String
    /// Authorization epoch the queue was last verified under; an epoch
    /// change fences (clears) queued feedback rather than replaying it
    /// under new authorization.
    var epoch: Int64? = nil
    var queue: [Event] = []
    var desired: [String: Desired] = [:]
    var known: [String: Known] = [:]

    func validates() -> Bool {
        !binding.isEmpty && queue.count <= Self.maxQueued
            && desired.count <= Self.maxTracked && known.count <= Self.maxTracked
            && queue.allSatisfy { FeedHostProjection.validID($0.eventID)
                && FeedHostProjection.validID($0.artifactID)
                && FeedHostProjection.validID($0.artifactRevision)
                && Self.actions.contains($0.action) && $0.attempts >= 0
                && Self.artifactKinds.contains($0.artifactKind ?? "feed_post") }
    }

    /// Admit one intent. False = not durably admissible (no artifact
    /// revision to CAS against, queue full, impression: never recorded);
    /// the caller keeps its local state and flags it not admitted.
    mutating func admit(_ intent: FeedInteractionIntent) -> Bool {
        guard let artifactRevision = intent.artifactRevision,
              Self.artifactKinds.contains(intent.artifactKind),
              FeedHostProjection.validID(intent.hostID),
              FeedHostProjection.validID(artifactRevision) else { return false }
        var next = desired[intent.hostID] ?? Desired(
            reaction: known[intent.hostID].flatMap { $0.reaction == "none" ? nil : $0.reaction },
            dismissed: known[intent.hostID]?.dismissed ?? false)
        var actions: [String] = []
        switch intent.kind {
        case .impression:
            return false // reading is not taste evidence; never queued
        case .discuss:
            if !next.discussed { next.discussed = true; actions.append("discuss") }
        case .accept:
            guard intent.artifactKind == "idea_proposal" else { return false }
            if next.accepted != true { next.accepted = true; actions.append("accept") }
        case .feedback(let reaction, let dismissed):
            let wanted = reaction?.rawValue
            if wanted != next.reaction {
                actions.append(wanted ?? "clear_reaction")
                next.reaction = wanted
            }
            if dismissed != next.dismissed {
                actions.append(dismissed ? "dismiss" : "restore")
                next.dismissed = dismissed
            }
            // A first clear/restore with nothing admitted or known is a
            // no-op on the host too; do not manufacture a revision.
            if desired[intent.hostID] == nil, known[intent.hostID] == nil,
               wanted == nil, !dismissed { actions = [] }
        }
        guard queue.count + actions.count <= Self.maxQueued,
              desired[intent.hostID] != nil || desired.count < Self.maxTracked
        else { return false }
        for (index, action) in actions.enumerated() {
            queue.append(Event(
                eventID: "evt.\(intent.id.uuidString.lowercased()).\(index)",
                artifactID: intent.hostID, artifactRevision: artifactRevision,
                action: action, occurredAt: intent.occurredAt,
                artifactKind: intent.artifactKind == "feed_post" ? nil : intent.artifactKind))
        }
        desired[intent.hostID] = next
        return true
    }

    /// Seed CAS bases from synced host feedback_state. Host truth wins
    /// for known; desired (local intent) is left untouched.
    mutating func seedKnown(from states: [String: PersonalizationFeedbackState]) {
        for state in states.values where Self.artifactKinds.contains(state.artifactKind) {
            known[state.artifactID] = Known(revision: state.revision,
                                            reaction: state.reaction,
                                            dismissed: state.dismissed)
        }
    }

    /// True when synced host state already reflects this event's effect
    /// (the crash-after-apply case): safe to drop without re-sending.
    func satisfied(_ event: Event) -> Bool {
        guard let state = known[event.artifactID] else { return false }
        switch event.action {
        case "like": return state.reaction == "like"
        case "dislike": return state.reaction == "dislike"
        case "clear_reaction": return state.reaction == "none"
        case "dismiss": return state.dismissed
        case "restore": return !state.dismissed
        default: return false // discuss is not on the wire; replay is idempotent
        }
    }

    /// Exact wire payload for the head event, CAS base filled in now.
    func payload(for event: Event, scope: PersonalizationScope) throws -> Data {
        try PersonalizationEnvelope.requestBody(kind: "feedback", scope: scope, data: [
            "event_id": event.eventID, "artifact_kind": event.artifactKind ?? "feed_post",
            "artifact_id": event.artifactID, "revision": event.artifactRevision,
            "occurred_at": PersonalizationWire.stamp(event.occurredAt),
            "action": event.action,
            "previous_feedback_revision": known[event.artifactID]?.revision ?? NSNull(),
        ] as [String: Any])
    }

    /// Apply a host ack: dequeue the event and chain its feedback
    /// revision as the next CAS base for that artifact.
    mutating func applyAck(_ ack: PersonalizationAck) -> Bool {
        guard let head = queue.first, head.eventID == ack.eventID else { return false }
        queue.removeFirst()
        var state = known[head.artifactID] ?? Known()
        state.revision = ack.feedbackRevision
        switch head.action {
        case "like": state.reaction = "like"
        case "dislike": state.reaction = "dislike"
        case "clear_reaction": state.reaction = "none"
        case "dismiss": state.dismissed = true
        case "restore": state.dismissed = false
        default: break
        }
        known[head.artifactID] = state
        return true
    }

    /// Epoch fencing: feedback queued under a previous authorization
    /// epoch is cleared, never replayed under the new one.
    mutating func fence(epoch current: Int64) {
        if let epoch, epoch != current {
            queue = []; desired = [:]; known = [:]
        }
        epoch = current
    }
}

// MARK: Shared composition owner for Feed and Ideas

@MainActor
final class PersonalizationSyncCoordinator: FeedHostClient, FeedInteractionSink {
    private let enrollments: any PersonalizationEnrollmentSource
    private let transport: any PersonalizationTransport
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    private let nonce: () -> Data
    private var binding: String?
    private var projection: PersonalizationProjection?
    /// Display lease of `projection`, cleared with it. Never persisted.
    private var lease: PersonalizationLease?
    private var feedDelivered: Int64?
    private var inflight: (id: UUID, binding: String, task: Task<Synced, Error>)?
    private weak var connection: HermesConnection?

// MARK: Feedback transport (FeedInteractionSink)

    private var feedbackDrain: (binding: String, task: Task<Void, Never>)?
    private var feedbackRetryAt: Date = .distantPast
    private var instructionsDrain: (binding: String, task: Task<Void, Never>)?
    private var instructionsRetryAt: Date = .distantPast
    private var deviceLanguageTask: Task<Void, Never>?
    private var lastDeviceLanguageAttempt: (tag: String, retryAt: Date)?

    /// One pending standing-instructions save. Latest text wins: a newer
    /// save replaces an unsent older one, so the queue is a single slot.
    struct PendingInstructions: Codable, Equatable {
        var binding: String
        var requestID: String
        var text: String
    }
    var instructionsDirectory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("coco-personalization-instructions", isDirectory: true)

    private func instructionsFile(_ binding: String) -> URL {
        let digest = SHA256.hash(data: Data(binding.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return instructionsDirectory.appendingPathComponent(digest + ".json")
    }

    private func loadPendingInstructions(_ binding: String) -> PendingInstructions? {
        let file = instructionsFile(binding)
        guard let data = try? Data(contentsOf: file), data.count <= 65_536,
              let pending = try? JSONDecoder().decode(PendingInstructions.self, from: data),
              pending.binding == binding, !pending.text.isEmpty,
              pending.text.count <= FeedPreferences.maximumInstructionLength
        else { return nil }
        return pending
    }

    @discardableResult
    private func persistPendingInstructions(_ pending: PendingInstructions?) -> Bool {
        // Binding is needed to locate the file even when clearing.
        guard let pending else { return true }
        do {
            try FileManager.default.createDirectory(
                at: instructionsDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let file = instructionsFile(pending.binding)
            try JSONEncoder().encode(pending).write(to: file, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }

    private func clearPendingInstructions(_ binding: String) {
        try? FileManager.default.removeItem(at: instructionsFile(binding))
    }

    /// Queue the saved instructions for /v1/settings. Admission is durable
    /// queueing under the verified enrollment binding only; an enrollment
    /// without the settings route (paired before it existed) still queues,
    /// and the drain simply waits -- re-pairing re-admits the current text
    /// from the Feed store, so nothing is stranded under the old binding.
    func admitInstructions(_ text: String, scope: CocoSettingsScope,
                           connection: HermesConnection) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard scope.isCurrent(connection), !trimmed.isEmpty,
              trimmed.count <= FeedPreferences.maximumInstructionLength,
              let resolved = resolve(scope) else { return false }
        let binding = feedbackBinding(scope, resolved.0)
        // Deterministic request id: retrying the same save is idempotent
        // on the host instead of minting a new revision each time.
        let digest = SHA256.hash(data: Data(trimmed.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let pending = PendingInstructions(
            binding: binding, requestID: "fi." + String(digest.prefix(32)), text: trimmed)
        guard persistPendingInstructions(pending) else { return false }
        attach(connection)
        kickInstructionsDrain(scope: scope, connection: connection)
        return true
    }

    private func kickInstructionsDrain(scope: CocoSettingsScope, connection: HermesConnection) {
        guard instructionsDrain == nil, now() >= instructionsRetryAt,
              let resolved = resolve(scope),
              resolved.0.routes.contains("/v1/settings") else { return }
        let binding = feedbackBinding(scope, resolved.0)
        guard loadPendingInstructions(binding) != nil else { return }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.instructionsDrain?.binding == binding { self.instructionsDrain = nil } }
            await self.drainInstructions(scope: scope, connection: connection, binding: binding)
        }
        instructionsDrain = (binding, task)
    }

    /// Synchronize first for the current settings revision/flags (the CAS
    /// base), then send one settings_update carrying only the new
    /// instructions: flags and exclusions echo the host's own values, so
    /// this write can never change consent. A host that already holds the
    /// same text settles the queue without a write.
    private func drainInstructions(scope: CocoSettingsScope, connection: HermesConnection,
                                   binding: String) async {
        var staleRefreshes = 0
        while !Task.isCancelled, scope.isCurrent(connection),
              let resolved = resolve(scope),
              feedbackBinding(scope, resolved.0) == binding,
              resolved.0.routes.contains("/v1/settings"),
              let pending = loadPendingInstructions(binding) {
            let synced: Synced
            do { synced = try await synchronize(scope, connection: connection) }
            catch {
                if Self.revokesBinding(error) { clearPendingInstructions(binding) }
                else { instructionsRetryAt = now().addingTimeInterval(60) }
                return
            }
            let settings = synced.projection.settings
            guard settings.enabled, settings.feedEnabled else { return }
            if settings.feedInstructions == pending.text {
                clearPendingInstructions(binding)
                return
            }
            do {
                let body = try PersonalizationEnvelope.requestBody(
                    kind: "settings_update", scope: synced.projection.scope, data: [
                        "request_id": pending.requestID,
                        "expected_revision": settings.revision,
                        "enabled": settings.enabled,
                        "feed_enabled": settings.feedEnabled,
                        "ideas_enabled": settings.ideasEnabled,
                        "excluded_categories": settings.excludedCategories.sorted(),
                        "feed_instructions": pending.text,
                    ] as [String: Any])
                let (status, epoch, reply) = try await send(
                    "/v1/settings", body: body, enrollment: resolved.0,
                    signer: resolved.1, scope: scope, connection: connection)
                switch try PersonalizationEnvelope.decode(
                    reply, status: status, signedEpoch: epoch,
                    expected: "personalization_settings",
                    audience: resolved.0.audience) {
                case .settings(let updated):
                    guard updated.feedInstructions == pending.text else {
                        throw PersonalizationWireError.invalid
                    }
                    // A newer save may have replaced the slot while sending.
                    if loadPendingInstructions(binding) == pending {
                        clearPendingInstructions(binding)
                    }
                    return
                case .error(let code, _, let retryAfter):
                    throw PersonalizationWireError.host(code: code, retryAfter: retryAfter)
                case .bootstrap, .syncPage, .ack:
                    throw PersonalizationWireError.invalid
                }
            } catch PersonalizationWireError.host(let code, let retryAfter) {
                switch code {
                case "stale_revision" where staleRefreshes < 2:
                    staleRefreshes += 1
                    continue
                case "unauthenticated", "forbidden", "stale_epoch", "reset_required",
                     "invalid_request", "unsupported_schema":
                    // Refused as shaped/authorized: keep the local text,
                    // drop the queue rather than loop. The next save or
                    // Feed open re-admits under current authority.
                    clearPendingInstructions(binding)
                    return
                default:
                    instructionsRetryAt = now().addingTimeInterval(
                        TimeInterval(min(max(retryAfter ?? 60, 5), 600)))
                    return
                }
            } catch {
                instructionsRetryAt = now().addingTimeInterval(60)
                return
            }
        }
    }
    /// Independent of Feed leases/visibility. Negotiate with a language-free
    /// signed probe; an older host or unappointed enrollment gets no tag.
    private func reportDeviceLanguage(_ state: PersonalizationProjection,
                                      scope: CocoSettingsScope, connection: HermesConnection) {
        let localizations = Bundle.main.localizations.filter { $0 != "Base" }
        let preferred = localizations.count > 1 ? Bundle.main.preferredLocalizations.first : nil
        guard deviceLanguageTask == nil, scope.isCurrent(connection),
              let identifier = preferred ?? Locale.preferredLanguages.first,
              let tag = PersonalizationDeviceLanguage.canonicalTag(identifier),
              lastDeviceLanguageAttempt?.tag != tag || now() >= (lastDeviceLanguageAttempt?.retryAt ?? .distantPast),
              let resolved = resolve(scope), resolved.0.routes.contains("/v1/settings") else { return }
        lastDeviceLanguageAttempt = (tag, now().addingTimeInterval(300))
        deviceLanguageTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.deviceLanguageTask = nil } }
            @MainActor func current() -> Bool {
                !Task.isCancelled && scope.isCurrent(connection) && self.projection?.scope == state.scope
            }
            @MainActor func sendSetting(_ data: [String: Any]) async throws -> PersonalizationDeviceLanguage? {
                guard current() else { throw CancellationError() }
                let settings = state.settings
                let body = try PersonalizationEnvelope.requestBody(kind: "settings_update", scope: state.scope, data: [
                    "request_id": UUID().uuidString,
                    "expected_revision": settings.revision,
                    "enabled": settings.enabled,
                    "feed_enabled": settings.feedEnabled,
                    "ideas_enabled": settings.ideasEnabled,
                    "excluded_categories": settings.excludedCategories.sorted(),
                    "feed_device_language": data,
                ])
                let (status, epoch, reply) = try await self.send(
                    "/v1/settings", body: body, enrollment: resolved.0,
                    signer: resolved.1, scope: scope, connection: connection)
                guard current(), epoch == state.scope.epoch,
                      case .settings(let updated) = try PersonalizationEnvelope.decode(
                        reply, status: status, signedEpoch: epoch, expected: "personalization_settings",
                        audience: resolved.0.audience, allowsDeviceLanguage: true) else { return nil }
                guard updated.enabled && updated.feedEnabled else { return nil }
                return updated.deviceLanguage
            }
            do {
                let version = PersonalizationDeviceLanguage.version
                guard let advertised = try await sendSetting(["version": version]), advertised.tag != tag else { return }
                guard try await sendSetting(["version": version, "expected_revision": advertised.revision,
                                             "tag": tag])?.tag == tag else { return }
            } catch {
                // No projection purge, fallback, or unsupported-host retry loop.
            }
        }
    }

    var feedbackDirectory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("coco-personalization-feedback", isDirectory: true)

    private func feedbackBinding(_ scope: CocoSettingsScope,
                                 _ enrollment: PersonalizationVerifiedEnrollment) -> String {
        [scope.server.address, scope.server.installID ?? "", scope.profile,
         enrollment.audience.enrollmentID, enrollment.audience.scopeID]
            .joined(separator: "\n")
    }

    private func feedbackFile(_ binding: String) -> URL {
        let digest = SHA256.hash(data: Data(binding.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return feedbackDirectory.appendingPathComponent(digest + ".json")
    }

    private func loadOutbox(_ binding: String) -> FeedFeedbackOutbox? {
        let file = feedbackFile(binding)
        guard FileManager.default.fileExists(atPath: file.path) else {
            return FeedFeedbackOutbox(binding: binding)
        }
        guard let data = try? Data(contentsOf: file), data.count <= 1_048_576,
              let outbox = try? JSONDecoder().decode(FeedFeedbackOutbox.self, from: data),
              outbox.binding == binding, outbox.validates() else { return nil }
        return outbox
    }

    private func persistOutbox(_ outbox: FeedFeedbackOutbox) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: feedbackDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(outbox)
            let file = feedbackFile(outbox.binding)
            try data.write(to: file, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }

    /// Production sink. Admission is durable queueing under the verified
    /// enrollment binding only: an older host/enrollment without the
    /// /v1/feedback route, a missing artifact revision, or a full queue
    /// admits nothing and the local change stays flagged not admitted.
    /// Impressions are never admitted (reading is not taste evidence).
    func admit(_ intent: FeedInteractionIntent, scope: CocoSettingsScope,
               connection: HermesConnection) -> Bool {
        guard scope.isCurrent(connection), let resolved = resolve(scope),
              resolved.0.routes.contains("/v1/feedback") else { return false }
        let binding = feedbackBinding(scope, resolved.0)
        guard var outbox = loadOutbox(binding), outbox.admit(intent),
              persistOutbox(outbox) else { return false }
        attach(connection)
        kickFeedbackDrain(scope: scope, connection: connection)
        return true
    }

    private func kickFeedbackDrain(scope: CocoSettingsScope, connection: HermesConnection) {
        guard feedbackDrain == nil, now() >= feedbackRetryAt,
              let resolved = resolve(scope),
              resolved.0.routes.contains("/v1/feedback") else { return }
        let binding = feedbackBinding(scope, resolved.0)
        guard loadOutbox(binding)?.queue.isEmpty == false else { return }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.feedbackDrain?.binding == binding { self.feedbackDrain = nil } }
            await self.drainFeedback(scope: scope, connection: connection, binding: binding)
        }
        feedbackDrain = (binding, task)
    }

    /// Sequential signed sends, CAS-chained. Synchronizes first so the
    /// scope epoch, settings and feedback_state CAS bases are current;
    /// offline/rate-limited stops with bounded backoff and keeps the
    /// queue for the next admit/activate/refresh. Revocation or an epoch
    /// change fences the queue instead of replaying under new authority.
    private func drainFeedback(scope: CocoSettingsScope, connection: HermesConnection,
                               binding: String) async {
        var staleRefreshes = 0
        while !Task.isCancelled, scope.isCurrent(connection),
              let resolved = resolve(scope),
              feedbackBinding(scope, resolved.0) == binding,
              var outbox = loadOutbox(binding), !outbox.queue.isEmpty {
            let synced: Synced
            do { synced = try await synchronize(scope, connection: connection) }
            catch {
                if Self.revokesBinding(error) {
                    outbox.queue = []; outbox.desired = [:]; outbox.known = [:]
                    _ = persistOutbox(outbox)
                } else { feedbackRetryAt = now().addingTimeInterval(60) }
                return
            }
            guard synced.projection.feedEnabled else { return }
            outbox.fence(epoch: synced.projection.scope.epoch)
            outbox.seedKnown(from: synced.projection.feedbackStates)
            guard persistOutbox(outbox) else { return }
            // Send FIFO under this one verified scope; acks chain the CAS
            // base locally, so no re-sync per event. Only a stale CAS
            // breaks out to re-sync (bounded), for the satisfied check.
            var resync = false
            while !resync, let head = outbox.queue.first {
                if staleRefreshes > 0, outbox.satisfied(head) {
                    outbox.queue.removeFirst(); staleRefreshes = 0
                    guard persistOutbox(outbox) else { return }
                    continue
                }
                do {
                    let body = try outbox.payload(for: head, scope: synced.projection.scope)
                    let (status, epoch, reply) = try await send(
                        "/v1/feedback", body: body, enrollment: resolved.0,
                        signer: resolved.1, scope: scope, connection: connection)
                    switch try PersonalizationEnvelope.decode(
                        reply, status: status, signedEpoch: epoch, expected: "ack",
                        audience: resolved.0.audience) {
                    case .ack(let ack):
                        guard outbox.applyAck(ack), persistOutbox(outbox) else { return }
                        staleRefreshes = 0
                    case .error(let code, _, let retryAfter):
                        throw PersonalizationWireError.host(code: code, retryAfter: retryAfter)
                    case .bootstrap, .syncPage, .settings:
                        throw PersonalizationWireError.invalid
                    }
                } catch PersonalizationWireError.host(let code, let retryAfter) {
                    switch code {
                    case "stale_revision" where staleRefreshes < 2:
                        staleRefreshes += 1
                        resync = true
                    case "invalid_request", "unsupported_schema", "stale_revision":
                        // Older host rejects this action shape, or the post or
                        // idea is gone even after two fresh reads: drop the
                        // one event, keep the rest, never loop on it.
                        outbox.queue.removeFirst()
                        guard persistOutbox(outbox) else { return }
                    case "unauthenticated", "forbidden", "stale_epoch", "reset_required":
                        outbox.queue = []; outbox.desired = [:]; outbox.known = [:]
                        _ = persistOutbox(outbox)
                        return
                    default:
                        feedbackRetryAt = now().addingTimeInterval(
                            TimeInterval(min(max(retryAfter ?? 60, 5), 600)))
                        return
                    }
                } catch {
                    feedbackRetryAt = now().addingTimeInterval(60)
                    return
                }
            }
            if !resync { return }
        }
    }

    /// One verified synchronization: the projection and its display lease.
    struct Synced {
        let projection: PersonalizationProjection
        let lease: PersonalizationLease?
    }

    init(enrollments: any PersonalizationEnrollmentSource, transport: any PersonalizationTransport,
         now: @escaping () -> Date = Date.init,
         uptime: @escaping () -> TimeInterval = PersonalizationLease.continuousNow,
         nonce: @escaping () -> Data = { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }) {
        self.enrollments = enrollments
        self.transport = transport
        self.now = now
        self.uptime = uptime
        self.nonce = nonce
        PersonalizationEnrollmentChanges.register(self)
    }

    /// The Ideas reader has no connection parameter; it uses the attached one
    /// and still checks that the requested scope is current.
    func attach(_ connection: HermesConnection) { self.connection = connection }

    /// Scope switch, disconnect or profile change: purge every in-memory
    /// projection, lease and in-flight sync, and re-read the enrollment for
    /// the new scope. Nothing from the previous scope can be reused.
    func activate(_ scope: CocoSettingsScope?, connection: HermesConnection) {
        attach(connection)
        recordCache = nil
        reset()
        binding = nil
        // Offline replay: queued feedback drains on (re)activation. A
        // drain bound to a previous scope is cancelled, never carried over.
        if let scope {
            if let drain = feedbackDrain,
               resolve(scope).map({ feedbackBinding(scope, $0.0) }) != drain.binding {
                drain.task.cancel()
                feedbackDrain = nil
            }
            kickFeedbackDrain(scope: scope, connection: connection)
            if let drain = instructionsDrain,
               resolve(scope).map({ feedbackBinding(scope, $0.0) }) != drain.binding {
                drain.task.cancel()
                instructionsDrain = nil
            }
            kickInstructionsDrain(scope: scope, connection: connection)
        }
    }

    private var recordCache: (key: String, record: PersonalizationEnrollmentRecord?)?

    private func record(_ scope: CocoSettingsScope) -> PersonalizationEnrollmentRecord? {
        let key = [scope.server.address, scope.server.installID ?? "", scope.profile].joined(separator: "\n")
        if let recordCache, recordCache.key == key { return recordCache.record }
        let value = enrollments.record(for: scope)
        recordCache = (key, value)
        return value
    }

    /// Call after a verified pairing or local unlink changes the Keychain.
    func invalidateEnrollments() {
        recordCache = nil
        reset()
        binding = nil
    }

    private func resolve(_ scope: CocoSettingsScope) -> (PersonalizationVerifiedEnrollment, (Data) throws -> Data)? {
        guard let verified = record(scope)?.verified(for: scope, now: now()),
              let signer = enrollments.signer(for: verified) else { return nil }
        return (verified, signer)
    }

    /// True only for a strictly verified enrollment of this exact scope.
    func serves(_ scope: CocoSettingsScope) -> Bool {
        record(scope)?.verified(for: scope, now: now()) != nil
    }

    private func reset() {
        deviceLanguageTask?.cancel()
        deviceLanguageTask = nil
        lastDeviceLanguageAttempt = nil
        inflight?.task.cancel()
        inflight = nil
        projection = nil
        lease = nil
        feedDelivered = nil
    }

    /// Errors after which nothing synchronized under this binding may be
    /// reused: lost enrollment, authentication/authorization failure, or a
    /// changed scope/epoch. Transient failures keep the (unexposed) checkpoint.
    static func revokesBinding(_ error: Error) -> Bool {
        let wire = (error as? PersonalizationPageFailure)?.error ?? error as? PersonalizationWireError
        switch wire {
        case .notEnrolled?, .resetRequired?: return true
        case .host(let code, _)?: return ["unauthenticated", "forbidden", "stale_epoch", "reset_required"].contains(code)
        default: return false
        }
    }

    private func synchronize(_ scope: CocoSettingsScope, connection: HermesConnection) async throws -> Synced {
        guard scope.isCurrent(connection), let resolved = resolve(scope) else {
            // No verified enrollment for this scope: drop any earlier state.
            reset()
            binding = nil
            throw PersonalizationWireError.notEnrolled
        }
        let (enrollment, signer) = resolved
        let key = [scope.server.address, scope.server.installID ?? "", scope.profile, scope.generation.uuidString,
                   enrollment.audience.enrollmentID].joined(separator: "\n")
        if binding != key { reset(); binding = key }
        if let inflight, inflight.binding == key { return try await inflight.task.value }
        let id = UUID()
        let task = Task<Synced, Error> { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.run(enrollment, signer: signer, scope: scope, connection: connection, binding: key)
        }
        inflight = (id, key, task)
        defer { if inflight?.id == id { inflight = nil } }
        do {
            return try await task.value
        } catch {
            if Self.revokesBinding(error), binding == key { reset() }
            throw error
        }
    }

    /// The proof and dashboard admission must bind to the same current connection.
    private func send(_ route: String, body: Data, enrollment: PersonalizationVerifiedEnrollment,
                      signer: (Data) throws -> Data, scope: CocoSettingsScope,
                      connection: HermesConnection) async throws -> (Int, Int64?, Data) {
        guard let url = enrollment.url(for: route) else { throw PersonalizationWireError.notEnrolled }
        let signed = try PersonalizationSignature.sign(route: route, body: body, audience: enrollment.audience,
                                                       issuedAt: now(), nonce: nonce(), signer: signer)
        let headers = try PersonalizationSignature.outboundHeaders(signed.headers)
        let response: PersonalizationHTTPResponse
        do { response = try await transport.post(url, headers: headers, body: body, scope: scope, connection: connection) }
        catch is CancellationError { throw CancellationError() }
        catch let error as PersonalizationWireError { throw error }
        catch let error as URLError where error.code == .notConnectedToInternet { throw error }
        catch { throw PersonalizationWireError.transport }
        let epoch = try PersonalizationSignature.verifyResponse(route: route, audience: enrollment.audience,
            nonce: signed.nonce, status: response.status, cacheControl: response.cacheControl,
            epochHeader: response.epoch, signatureHeader: response.signature, body: response.body)
        return (response.status, epoch, response.body)
    }

    private func run(_ enrollment: PersonalizationVerifiedEnrollment, signer: @escaping (Data) throws -> Data,
                     scope: CocoSettingsScope, connection: HermesConnection,
                     binding key: String) async throws -> Synced {
        func current() throws {
            guard !Task.isCancelled, binding == key, scope.isCurrent(connection) else { throw CancellationError() }
        }
        // The lease clock starts before the request leaves the device.
        let requestedAt = uptime()
        let (status, epoch, body) = try await send("/v1/bootstrap", body: Data("{}".utf8), enrollment: enrollment,
                                                   signer: signer, scope: scope, connection: connection)
        try current()
        let boot: PersonalizationBootstrap
        switch try PersonalizationEnvelope.decode(body, status: status, signedEpoch: epoch, expected: "bootstrap",
                                                  audience: enrollment.audience) {
        case .bootstrap(let value): boot = value
        case .error(let code, _, let retryAfter): throw PersonalizationWireError.host(code: code, retryAfter: retryAfter)
        case .syncPage, .ack, .settings: throw PersonalizationWireError.invalid
        }
        // Until this sync completes, nothing from the previous one is displayable.
        lease = nil
        var state: PersonalizationProjection
        if var previous = projection, previous.scope == boot.scope, boot.highWatermark >= previous.committed {
            previous.settings = boot.settings
            state = previous
        } else {
            // New scope or epoch, or a regressed watermark: nothing old survives.
            feedDelivered = nil
            state = PersonalizationProjection(scope: boot.scope, settings: boot.settings)
        }
        guard boot.enabled, boot.settings.enabled else {
            // Master disable clears every projection; bootstrap stays available.
            var disabled = PersonalizationProjection(scope: boot.scope, settings: boot.settings)
            disabled.settings = PersonalizationSettings(id: boot.settings.id, revision: boot.settings.revision,
                enabled: false, feedEnabled: false, ideasEnabled: false, excludedCategories: boot.settings.excludedCategories)
            projection = disabled
            feedDelivered = nil
            return Synced(projection: disabled, lease: nil)
        }
        projection = state
        var chain: PersonalizationSyncChain
        do {
            chain = try await self.chain(state.synchronized ? .delta : .snapshot, state: &state, enrollment: enrollment,
                                         signer: signer, scope: scope, connection: connection, current: current)
        } catch PersonalizationWireError.resetRequired {
            try current()
            feedDelivered = nil
            state = PersonalizationProjection(scope: boot.scope, settings: boot.settings)
            projection = state
            chain = try await self.chain(.snapshot, state: &state, enrollment: enrollment, signer: signer, scope: scope, connection: connection, current: current)
        }
        try current()
        projection = state
        lease = PersonalizationLease.grant(requestedAt: requestedAt, pageSeconds: chain.leaseSeconds,
                                           bootstrapExpiry: boot.leaseExpiresAt, lastGeneratedAt: chain.generatedAt)
        return Synced(projection: state, lease: lease)
    }

    private func chain(_ mode: PersonalizationSyncMode, state: inout PersonalizationProjection,
                       enrollment: PersonalizationVerifiedEnrollment, signer: @escaping (Data) throws -> Data,
                       scope: CocoSettingsScope, connection: HermesConnection,
                       current: () throws -> Void) async throws -> PersonalizationSyncChain {
        var chain = PersonalizationSyncChain(mode: mode, base: state.committed, startedAt: uptime())
        while !chain.finished {
            let body = try PersonalizationEnvelope.requestBody(kind: "sync_request", scope: state.scope, data: chain.request)
            let (status, epoch, reply) = try await send("/v1/sync", body: body, enrollment: enrollment, signer: signer,
                                                        scope: scope, connection: connection)
            try current()
            let page: PersonalizationSyncPage
            switch try PersonalizationEnvelope.decode(reply, status: status, signedEpoch: epoch, expected: "sync_page",
                                                      audience: enrollment.audience) {
            case .syncPage(let scope, let data):
                guard scope == state.scope else {
                    // The epoch moved after bootstrap: drop everything and bootstrap again.
                    projection = nil
                    feedDelivered = nil
                    throw PersonalizationWireError.host(code: "stale_epoch", retryAfter: nil)
                }
                do { page = try PersonalizationSyncPage.decode(data) }
                catch let failure as PersonalizationPageFailure {
                    for fence in failure.fences { state.hide(fence); projection?.hide(fence) }
                    throw failure
                }
            case .error(let code, _, let retryAfter):
                if code == "reset_required" && mode == .delta { throw PersonalizationWireError.resetRequired }
                throw PersonalizationWireError.host(code: code, retryAfter: retryAfter)
            case .bootstrap, .ack, .settings: throw PersonalizationWireError.invalid
            }
            // Verified tombstones hide immediately, before staging completes.
            let fences = page.changes.compactMap { change -> PersonalizationTombstone? in
                if case .tombstone(let tombstone) = change.entity { return tombstone }
                return nil
            }
            for fence in fences { state.hide(fence); projection?.hide(fence) }
            do {
                for transaction in try chain.accept(page, byteCount: reply.count, now: uptime()) {
                    try state.apply(transaction)
                }
            } catch let error as PersonalizationWireError where error == .resetRequired {
                throw error
            } catch {
                throw PersonalizationPageFailure(error: .invalid, fences: fences)
            }
        }
        try state.finish(at: chain.nextBase)
        return chain
    }

    // MARK: Feed adapter

    static func feedError(_ error: Error) -> FeedHostClientError {
        if let error = error as? FeedHostClientError { return error }
        if let failure = error as? PersonalizationPageFailure { return feedError(failure.error) }
        switch error as? PersonalizationWireError {
        case .notEnrolled?: return .unavailable
        case .transport?: return .temporarilyUnavailable
        case .resetRequired?: return .resetRequired
        case .host(let code, _)?:
            switch code {
            case "unauthenticated", "forbidden": return .authorizationRequired
            case "stale_epoch", "reset_required": return .resetRequired
            case "rate_limited", "unavailable", "replay_detected": return .temporarilyUnavailable
            case "admission_unavailable": return .unavailable
            default: return .invalid
            }
        default:
            if let error = error as? URLError { return error.code == .notConnectedToInternet ? .offline : .temporarilyUnavailable }
            return .invalid
        }
    }

    static func uuid(_ parts: String...) -> UUID {
        var bytes = Array(SHA256.hash(data: Data((["coco.personalization.v1"] + parts).joined(separator: "\n").utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return bytes.withUnsafeBufferPointer { NSUUID(uuidBytes: $0.baseAddress!) as UUID }
    }

    static func feedCategory(_ token: String) -> FeedHostCategory {
        // Host category tokens are snake_case; recipe categories such as
        // briefing/news/opportunity previously fell through to .other, so
        // most posts rendered with the generic document glyph.
        switch token {
        case "briefing": return .briefing
        case "news": return .news
        case "email": return .email
        case "messaging": return .messaging
        case "calendar": return .calendar
        case "project", "projects", "project_changes": return .project
        case "vault", "notes", "journals", "documents", "files", "library", "deliverables": return .vault
        case "agent_finding", "assistant_findings": return .agentFinding
        case "opportunity": return .opportunity
        case "goal", "goals": return .goal
        case "recommendation": return .recommendation
        default: return .other
        }
    }

    static func feedStatus(_ status: PersonalizationGenerationStatus?) -> FeedHostStatus {
        guard let status else { return FeedHostStatus(phase: .waiting, nextRun: nil, lastEdition: nil) }
        let phase: FeedHostStatus.Phase
        switch status.phase {
        case "generating": phase = .generating
        case "ready": phase = .ready
        case "failed": phase = .failed
        case "unavailable", "disabled": phase = .unavailable
        default: phase = .waiting
        }
        return FeedHostStatus(phase: phase, nextRun: status.nextRunAt ?? status.retryAt, lastEdition: status.lastSuccessAt)
    }

    static func feedEdition(_ edition: PersonalizationEdition, scope: PersonalizationScope) -> FeedEdition {
        let slot: FeedEdition.Slot
        switch edition.kind {
        case "morning": slot = .morning
        case "midday": slot = .midday
        case "evening": slot = .evening
        default: slot = .manual // "event" has no presentation slot of its own
        }
        return FeedEdition(id: uuid(scope.scopeID, "edition", edition.id), slot: slot, timeZoneID: edition.timezone,
                           createdAt: edition.createdAt, mode: .host, modelIdentifier: nil,
                           idempotencyKey: edition.slotKey,
                           orderedPostIDs: edition.postIDs.map { uuid(scope.scopeID, "post", $0) })
    }

    static func feedPost(_ post: PersonalizationPost, sequence: Int64, edition: FeedEdition,
                         scope: PersonalizationScope, categories: [String: String]) -> FeedPost {
        let grouped = Dictionary(grouping: post.sources, by: \.sourceID)
        // Destination provenance: the wire carries no source title or
        // URL, so a destination block's link is the only real one. The
        // block names its own source via source_id, which must match a
        // wire sources[].source_id (never a record id); a legacy post
        // with no source_id keeps the old single-source rule. A
        // multi-source post whose block names no cited source drops
        // the block rather than misattribute the destination.
        let article = post.blocks.first {
            FeedBlock.destinationKinds.contains($0.kind) && $0.destinationURL != nil
        }
        let articleSourceID: String?
        if let article {
            if let named = article.sourceID, grouped[named] != nil {
                articleSourceID = named
            } else if article.sourceID == nil && grouped.count == 1 {
                articleSourceID = grouped.keys.first
            } else {
                articleSourceID = nil
            }
        } else {
            articleSourceID = nil
        }
        let sources = grouped.keys.sorted().map { sourceID -> FeedHostSource in
            let refs = grouped[sourceID]!.map { [$0.recordID, $0.revision, $0.grantID, $0.grantRevision].joined(separator: "\n") }
            let revision = "v1-" + PersonalizationWire.sha256Hex(Data(refs.sorted().joined(separator: "\n\n").utf8)).prefix(40)
            let ownsArticle = sourceID == articleSourceID
            return FeedHostSource(id: sourceID, category: categories[sourceID] ?? post.category, revision: String(revision),
                                  title: ownsArticle ? (article?.title ?? "Authorized source") : "Authorized source",
                                  observedAt: post.createdAt, excerpt: nil,
                                  url: ownsArticle ? article?.destination : nil)
        }
        // Keep at most the one destination block whose destination
        // now belongs to the post's source; any other destination
        // block would fail the source check and take the whole page
        // with it.
        var keptArticle = false
        let blocks = post.blocks.filter { block in
            guard FeedBlock.destinationKinds.contains(block.kind) else { return true }
            guard let article, block.destination == article.destination, !keptArticle,
                  articleSourceID != nil else { return false }
            keptArticle = true
            return true
        }
        return FeedPost(id: uuid(scope.scopeID, "post", post.id), editionID: edition.id, headline: post.title,
            body: post.body, postedAt: post.createdAt, category: .update, sources: sources.map(\.reference), why: post.why,
            sourceRevisions: sources.map { FeedEvidenceRevision(source: $0.reference, revision: $0.revision) },
            hostDetails: FeedHostDetails(hostID: post.id, revision: sequence, origin: .generated,
                category: feedCategory(post.category), noveltyKey: post.semanticKey, relevance: post.relevance,
                urgency: post.urgency, sources: sources, attachments: [],
                emoji: post.emoji, artwork: post.artwork, action: post.action,
                blocks: blocks.isEmpty ? nil : blocks,
                artifactRevision: post.revision, expiresAt: post.expiresAt))
    }

    /// Cached Feed bytes are persisted, so only posts the host marked
    /// offline-displayable, unexpired and not excluded are ever delivered.
    private static func deliverable(_ post: PersonalizationPost, state: PersonalizationProjection, now: Date) -> Bool {
        post.offlineDisplayAllowed && !state.settings.excludedCategories.contains(post.category) &&
            (post.expiresAt.map { $0 > now } ?? true)
    }

    private func feedPage(_ state: PersonalizationProjection, owner: FeedOwner, base: Int64, full: Bool,
                          leaseSeconds: TimeInterval) -> FeedHostPage? {
        let status = Self.feedStatus(state.feedStatus)
        if !full && state.committed == base {
            // A page that does not advance the watermark can only carry status;
            // pending removals travel with the next advancing page.
            return FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner, kind: .delta, baseWatermark: base,
                watermark: base, requestedCursor: nil, nextCursor: nil, editions: [], posts: [], revokedSourceIDs: [],
                removedPostIDs: [], status: status, leaseSeconds: leaseSeconds)
        }
        let ids = full ? Set(state.posts.keys) : state.feedDelta.posts
        var editions: [String: FeedEdition] = [:]
        var transientEditions: [String: FeedEdition] = [:]
        var posts: [FeedPost] = []
        var transientPosts: [FeedPost] = []
        var removed = full ? Set<String>() : state.feedDelta.removedPosts
        let date = now()
        for id in ids.sorted() {
            guard let item = state.posts[id] else { continue }
            let excluded = state.settings.excludedCategories.contains(item.value.category)
            let expired = item.value.expiresAt.map { $0 <= date } ?? false
            // Host feedback state is authoritative for dismissal: a
            // dismissed post is never delivered again, so it cannot
            // resurrect on cold launch after the local record is gone.
            let feedback = state.feedbackStates["feed_post:" + id]
            guard !excluded, !expired, feedback?.dismissed != true,
                  let edition = state.editions[item.value.editionID]?.value else {
                if !full { removed.insert(id) }
                continue
            }
            let hostReaction: FeedReaction?
            switch feedback?.reaction {
            case "like", "love": hostReaction = .like
            case "dislike": hostReaction = .dislike
            default: hostReaction = nil
            }
            if item.value.offlineDisplayAllowed {
                let mapped = editions[edition.id] ?? Self.feedEdition(edition, scope: state.scope)
                editions[edition.id] = mapped
                var deliveredPost = Self.feedPost(item.value, sequence: item.sequence, edition: mapped,
                                           scope: state.scope, categories: state.sourceCategories)
                deliveredPost.reaction = hostReaction
                posts.append(deliveredPost)
            } else {
                // Current and authorized, but not offline-displayable: online-only.
                // Drop any previously persisted copy so the device never keeps
                // offline-forbidden bytes on disk.
                if !full { removed.insert(id) }
                let mapped = transientEditions[edition.id] ?? Self.feedEdition(edition, scope: state.scope)
                transientEditions[edition.id] = mapped
                var deliveredPost = Self.feedPost(item.value, sequence: item.sequence, edition: mapped,
                                                    scope: state.scope, categories: state.sourceCategories)
                deliveredPost.reaction = hostReaction
                transientPosts.append(deliveredPost)
            }
        }
        let revoked = full ? Set<String>() : state.feedDelta.revokedSources
        guard posts.count <= 1000, removed.count <= 1000, revoked.count <= 1000,
              transientPosts.count <= 1000 else { return nil }
        return FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner, kind: .delta, baseWatermark: base,
            watermark: state.committed, requestedCursor: nil, nextCursor: nil,
            editions: editions.values.sorted { $0.createdAt < $1.createdAt }, posts: posts,
            revokedSourceIDs: revoked, removedPostIDs: removed, status: status,
            leaseSeconds: leaseSeconds,
            transientEditions: transientEditions.values.sorted { $0.createdAt < $1.createdAt },
            transientPosts: transientPosts,
            replacesProjection: full)
    }

    func page(for request: FeedHostRequest, scope: CocoSettingsScope,
              connection: HermesConnection) async throws -> FeedHostPage {
        attach(connection)
        // History needs a pinned history cursor chain; never offered (nextCursor is always nil).
        guard request.kind == .delta, request.cursor == nil, let owner = FeedOwner(scope.server) else {
            throw FeedHostClientError.invalid
        }
        let synced: Synced
        do {
            synced = try await synchronize(scope, connection: connection)
        } catch let failure as PersonalizationPageFailure {
            let removed = Set(failure.fences.filter { $0.entityKind == "feed_post" }.map(\.id))
            let revoked = Set(failure.fences.filter { $0.entityKind == "source" }.map(\.id))
            if !removed.isEmpty || !revoked.isEmpty, removed.count <= 1000, revoked.count <= 1000 {
                // applyRevocationsOnly persists removals but never the watermark.
                throw FeedHostHideFence(page: FeedHostPage(version: FeedHostPage.projectionVersion, owner: owner,
                    kind: .delta, baseWatermark: request.watermark, watermark: request.watermark + 1,
                    requestedCursor: nil, nextCursor: nil, editions: [], posts: [], revokedSourceIDs: revoked,
                    removedPostIDs: removed, status: FeedHostStatus(phase: .failed, nextRun: nil, lastEdition: nil)),
                    failure: Self.feedError(failure))
            }
            throw Self.feedError(failure)
        } catch {
            if case .resetRequired = Self.feedError(error) { projection?.feedNeedsReset = true; feedDelivered = nil }
            throw Self.feedError(error)
        }
        let state = synced.projection
        guard state.feedEnabled else {
            projection?.feedNeedsReset = true
            feedDelivered = nil
            throw FeedHostClientError.disabled
        }
        // The Feed store measures the remaining lease on the same continuous
        // clock. Content that could not be displayed is not delivered at all.
        guard let lease = synced.lease, lease.remaining(at: uptime()) >= 1 else {
            throw FeedHostClientError.temporarilyUnavailable
        }
        reportDeviceLanguage(state, scope: scope, connection: connection)
        let leaseSeconds = lease.remaining(at: uptime())
        let full: Bool
        if !state.feedNeedsReset, let delivered = feedDelivered, delivered == request.watermark,
           !(state.committed == request.watermark && !state.feedDelta.isEmpty) {
            full = false
        } else if state.committed >= request.watermark {
            // Cold launch (or a lost delivery checkpoint): deliver the
            // authoritative full projection and let the store reconcile
            // its cache to it. The old route purged the cache and
            // re-delivered every live post fresh, which resurrected
            // dismissed posts and dropped reactions after every
            // close/reopen. Reconciliation preserves local feedback
            // for posts that remain and deletes absent ones.
            full = true
        } else {
            // The host watermark regressed (new epoch): nothing old
            // may survive, so the store still purges and restarts.
            projection?.feedNeedsReset = true
            feedDelivered = nil
            throw FeedHostClientError.resetRequired
        }
        guard let page = feedPage(state, owner: owner, base: request.watermark, full: full, leaseSeconds: leaseSeconds) else {
            projection?.feedNeedsReset = true
            feedDelivered = nil
            throw FeedHostClientError.resetRequired
        }
        if page.watermark != page.baseWatermark || full {
            projection?.feedDelta = PersonalizationProjection.FeedDelta()
            projection?.feedNeedsReset = false
            feedDelivered = page.watermark
        }
        return page
    }

    // MARK: Ideas adapter

    static func ideaKey(_ prefix: String, _ parts: [String]) -> String {
        prefix + PersonalizationWire.sha256Hex(Data(parts.joined(separator: "\n").utf8)).prefix(40)
    }

    static func artwork(_ category: String) -> IdeaProposal.Artwork {
        switch category {
        case "calendar", "reminders", "scheduled_jobs": return .calendar
        case "documents", "files", "notes", "journals", "vault", "library", "deliverables": return .document
        case "web_research", "assistant_findings": return .research
        case "email", "messaging": return .inbox
        case "projects", "project_changes", "tasks", "goals": return .project
        case "creative": return .creative
        case "learning": return .learning
        default: return .everyday
        }
    }

    /// What the list shows; the wire value is an identifier.
    static func ideaCategoryTitle(_ category: String) -> String {
        switch category {
        case "web_research", "assistant_findings": return "Research"
        case "documents", "files", "notes", "journals", "vault", "library", "deliverables": return "Documents"
        default:
            let words = category.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }

    /// Display-only projection. Readiness comes from the host; this client
    /// never derives execution permission from it (ADR-072-C).
    static func ideasBatch(_ state: PersonalizationProjection, owner: FeedOwner, now: Date) -> IdeaProposalBatch {
        var sources: [String: IdeaProposalSource] = [:]
        var capabilities: [String: IdeaProposalCapability] = [:]
        var connections: [String: IdeaProposalCapability] = [:]
        let ranked = state.proposals.values.filter { item in
            !state.settings.excludedCategories.contains(item.value.category) &&
                (item.value.expiresAt.map { $0 > now } ?? true)
        }.sorted {
            let lhs = $0.value.relevance + $0.value.usefulness + $0.value.urgency
            let rhs = $1.value.relevance + $1.value.usefulness + $1.value.urgency
            if lhs != rhs { return lhs > rhs }
            if $0.value.createdAt != $1.value.createdAt { return $0.value.createdAt > $1.value.createdAt }
            return $0.value.id < $1.value.id
        }.prefix(100)
        let proposals = ranked.map { item -> IdeaProposal in
            let p = item.value
            let refs = p.sources.map { ref -> IdeaProposalReference in
                let parts = [ref.sourceID, ref.recordID, ref.revision, ref.grantID, ref.grantRevision]
                let reference = IdeaProposalReference(id: ideaKey("s", parts), revision: ideaKey("r", parts))
                if sources[reference.id] == nil {
                    sources[reference.id] = IdeaProposalSource(reference: reference,
                        category: state.sourceCategories[ref.sourceID] ?? p.category, title: IdeaProposalSource.genericTitle)
                }
                return reference
            }
            var required: [String] = []
            var connected: [String] = []
            for requirement in p.requirements {
                let entity = state.capabilities[requirement.capabilityID]
                let granted = requirement.grantID != nil || p.readiness == .ready
                let id = ideaKey("c", [requirement.capabilityID, requirement.revision, requirement.operationID,
                                       p.readiness.rawValue, requirement.grantID ?? "-"])
                capabilities[id] = IdeaProposalCapability(id: id, label: requirement.operationID,
                    available: p.readiness != .blocked && granted && (entity.map { $0.available && $0.authorized } ?? true))
                if !required.contains(id) { required.append(id) }
                if let connection = requirement.connectionID, let revision = requirement.connectionRevision {
                    let key = ideaKey("n", [connection, revision, p.readiness.rawValue])
                    connections[key] = IdeaProposalCapability(id: key, label: "Connection",
                        available: p.readiness == .ready || p.readiness == .needs_info)
                    if !connected.contains(key) { connected.append(key) }
                }
            }
            // Host readiness wins: a non-ready proposal never presents as ready.
            var missing = p.missingInformation
            if p.readiness == .needs_info && missing.isEmpty { missing = ["Hermes needs more information."] }
            if (p.readiness == .blocked || p.readiness == .needs_authorization),
               required.allSatisfy({ capabilities[$0]?.available == true }),
               connected.allSatisfy({ connections[$0]?.available == true }) {
                let id = ideaKey("c", ["readiness", p.readiness.rawValue])
                capabilities[id] = IdeaProposalCapability(id: id, label: p.readiness == .blocked
                    ? "Unavailable on Hermes" : "Authorization on Hermes", available: false)
                if required.count < 24 { required.append(id) }
            }
            return IdeaProposal(id: ideaKey("p", [state.scope.scopeID, p.id]), semanticKey: ideaKey("k", [p.semanticKey]),
                category: ideaCategoryTitle(p.category), title: p.title, summary: p.summary, detail: p.detail, suitability: p.suitability,
                outcome: p.outcome, artwork: artwork(p.category), sources: refs,
                deliverables: p.deliverables.map { IdeaProposalDeliverable(title: $0.title, description: $0.description) },
                requiredCapabilities: Array(required.prefix(24)), requiredConnections: Array(connected.prefix(24)),
                missingInformation: missing, hostID: p.id, hostRevision: p.revision)
        }
        return IdeaProposalBatch(owner: owner, epoch: "epoch-\(state.scope.epoch)",
            sources: sources.values.sorted { $0.reference.id < $1.reference.id },
            capabilities: capabilities.values.sorted { $0.id < $1.id },
            connections: connections.values.sorted { $0.id < $1.id }, proposals: Array(proposals))
    }

    func ideasBatch(_ request: IdeaProposalRequest, scope: CocoSettingsScope) async throws -> IdeaProposalBatch {
        guard let connection, let owner = FeedOwner(scope.server), request.owner == owner else {
            throw PersonalizationWireError.notEnrolled
        }
        let synced = try await synchronize(scope, connection: connection)
        guard synced.projection.ideasEnabled else { throw PersonalizationWireError.host(code: "unavailable", retryAfter: nil) }
        guard let lease = synced.lease, lease.remaining(at: uptime()) >= 1 else { throw PersonalizationWireError.transport }
        var batch = Self.ideasBatch(synced.projection, owner: owner, now: now())
        batch.leaseSeconds = lease.remaining(at: uptime())
        return batch
    }
}
