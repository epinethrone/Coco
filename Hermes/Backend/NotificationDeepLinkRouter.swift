import Foundation

/// What a notification points at. Every target is a place to open;
/// none of them is a command. Approving or denying always happens in
/// the in-app approval surface with its normal consent and scope checks.
enum NotificationRouteTarget: Equatable, Sendable {
    case conversation(sessionID: String)
    case task(taskID: String, sessionID: String?)
    case approval(sessionID: String, approvalID: String)
    case routine(jobID: String)
}

enum NotificationEventKind: String, Codable, Sendable {
    case completion, approval, clarify, routine

    var category: NotificationCategoryKind {
        switch self {
        case .completion: .taskCompletion
        case .approval: .pendingApprovals
        case .clarify: .clarificationRequests
        case .routine: .scheduledRoutines
        }
    }
}

struct NotificationRoute: Equatable, Sendable {
    let scope: NotificationScope
    let kind: NotificationEventKind
    let target: NotificationRouteTarget
    let eventID: String?
    let expiresAt: Date?
}

enum NotificationRouteRejection: Error, Equatable, Sendable {
    case malformed
    case unsupportedVersion
    case notSignedIn
    case wrongInstallation
    case wrongProfile(expected: String, received: String)
    case unpaired
}

enum NotificationRouteDecision: Equatable, Sendable {
    /// Scope verified: open the exact target.
    case open(NotificationRoute)
    /// The approval's window has passed. Open its conversation without
    /// any approval affordance; the host decides what happened.
    case approvalExpired(NotificationRoute)
    case rejected(NotificationRouteRejection)

    var userMessage: String? {
        switch self {
        case .open: nil
        case .approvalExpired: "This approval request has expired. Nothing was approved from the notification."
        case .rejected(.notSignedIn): "Sign in to the Hermes host this notification came from to open it."
        case .rejected(.wrongInstallation): "This notification belongs to a different Hermes host, so Coco did not open it."
        case .rejected(.wrongProfile(_, let received)): "This notification belongs to the \(received) profile. Switch to that profile to open it."
        case .rejected(.unpaired): "Notifications from this host are no longer paired with this iPhone."
        case .rejected(.unsupportedVersion): "This notification uses a format this version of Coco does not support."
        case .rejected(.malformed): "Coco could not read this notification."
        }
    }
}

/// Parses notification payloads and `coco://` links into scoped routes,
/// then checks them against the signed-in installation and profile.
enum NotificationDeepLinkRouter {
    static let scheme = "coco"
    static let payloadKey = "coco"
    static let payloadVersion = 1
    /// The only custom notification action. It opens Coco after device
    /// authentication; there is deliberately no approve or deny action.
    static let reviewAction = "coco.action.review"
    static let approvalCategory = "coco.category.approval"

    // MARK: Parsing

    static func route(userInfo: [AnyHashable: Any]) -> Result<NotificationRoute, NotificationRouteRejection> {
        guard let body = userInfo[payloadKey] as? [String: Any] else { return .failure(.malformed) }
        let version = (body["v"] as? NSNumber)?.intValue ?? (body["v"] as? Int)
        guard version == payloadVersion else { return .failure(version == nil ? .malformed : .unsupportedVersion) }
        return build(kind: body["kind"] as? String,
                     install: body["install_id"] as? String,
                     profile: body["profile"] as? String,
                     session: body["session_id"] as? String,
                     task: body["task_id"] as? String,
                     approval: body["approval_id"] as? String,
                     job: body["job_id"] as? String,
                     event: body["event_id"] as? String,
                     expires: HermesDate.parse(body["expires_at"]))
    }

    static func route(url: URL) -> Result<NotificationRoute, NotificationRouteRejection> {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "notification",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .failure(.malformed)
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            // A repeated key is ambiguous: refuse rather than pick one.
            guard query[item.name] == nil, let value = item.value else { return .failure(.malformed) }
            query[item.name] = value
        }
        guard let version = query["v"].flatMap(Int.init) else { return .failure(.malformed) }
        guard version == payloadVersion else { return .failure(.unsupportedVersion) }
        return build(kind: query["kind"], install: query["install"], profile: query["profile"],
                     session: query["session"], task: query["task"], approval: query["approval"],
                     job: query["job"], event: query["event"],
                     expires: query["expires"].flatMap(Double.init).map { Date(timeIntervalSince1970: $0) })
    }

    private static func build(kind: String?, install: String?, profile: String?, session: String?,
                              task: String?, approval: String?, job: String?, event: String?,
                              expires: Date?) -> Result<NotificationRoute, NotificationRouteRejection> {
        guard let kind = kind.flatMap(NotificationEventKind.init(rawValue:)),
              let scope = NotificationScope(installationID: install, profileID: profile) else {
            return .failure(.malformed)
        }
        for value in [session, task, approval, job, event] where value != nil {
            guard NotificationIdentifier.isValid(value) else { return .failure(.malformed) }
        }
        let target: NotificationRouteTarget
        switch kind {
        case .approval:
            guard let session, let approval else { return .failure(.malformed) }
            target = .approval(sessionID: session, approvalID: approval)
        case .routine:
            guard let job else { return .failure(.malformed) }
            target = .routine(jobID: job)
        case .completion, .clarify:
            if let task { target = .task(taskID: task, sessionID: session) }
            else if let session { target = .conversation(sessionID: session) }
            else { return .failure(.malformed) }
        }
        return .success(NotificationRoute(scope: scope, kind: kind, target: target, eventID: event, expiresAt: expires))
    }

    // MARK: Authorisation

    /// Verifies the route against the signed-in scope. A route for another
    /// installation or profile is never opened in the current one.
    static func decide(_ parsed: Result<NotificationRoute, NotificationRouteRejection>,
                       activeScope: NotificationScope?,
                       isPaired: (NotificationScope) -> Bool,
                       now: Date = Date()) -> NotificationRouteDecision {
        let route: NotificationRoute
        switch parsed {
        case .failure(let reason): return .rejected(reason)
        case .success(let value): route = value
        }
        guard let activeScope else { return .rejected(.notSignedIn) }
        guard activeScope.installationID == route.scope.installationID else { return .rejected(.wrongInstallation) }
        guard activeScope.profileID == route.scope.profileID else {
            return .rejected(.wrongProfile(expected: activeScope.profileID, received: route.scope.profileID))
        }
        guard isPaired(route.scope) else { return .rejected(.unpaired) }
        if case .approval(let sessionID, _) = route.target, let expires = route.expiresAt, expires <= now {
            return .approvalExpired(NotificationRoute(scope: route.scope, kind: route.kind,
                                                      target: .conversation(sessionID: sessionID),
                                                      eventID: route.eventID, expiresAt: expires))
        }
        return .open(route)
    }

    /// The decision for a tapped notification or its action button. Every
    /// action, including an unknown one, resolves to opening a target; the
    /// dismiss action resolves to nothing. No action mutates an approval.
    static func decide(actionIdentifier: String, userInfo: [AnyHashable: Any],
                       activeScope: NotificationScope?, isPaired: (NotificationScope) -> Bool,
                       now: Date = Date()) -> NotificationRouteDecision? {
        guard actionIdentifier != "com.apple.UNNotificationDismissActionIdentifier" else { return nil }
        return decide(route(userInfo: userInfo), activeScope: activeScope, isPaired: isPaired, now: now)
    }
}
