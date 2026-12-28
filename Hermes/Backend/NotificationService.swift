import Foundation
import UIKit
import UserNotifications

// MARK: - Readiness inputs

enum NotificationPermission: Equatable, Sendable {
    case notDetermined, denied, authorized, provisional, ephemeral

    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .denied: self = .denied
        case .authorized: self = .authorized
        case .provisional: self = .provisional
        case .ephemeral: self = .ephemeral
        default: self = .notDetermined
        }
    }

    var allowsDelivery: Bool { self == .authorized || self == .provisional || self == .ephemeral }
}

/// Whether this build was signed with the APNs entitlement. Read from the
/// embedded provisioning profile when one exists; a failed registration
/// that names the entitlement is equally conclusive.
enum PushEntitlementStatus: Equatable, Sendable {
    case present(APNsEnvironment)
    case absent
    case unknown

    static func probe(bundle: Bundle = .main) -> PushEntitlementStatus {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return .unknown }
        return fromProvisioningProfile(data)
    }

    /// Extracts the signed plist from a provisioning profile's CMS envelope
    /// without verifying the signature; the result only explains readiness.
    static func fromProvisioningProfile(_ data: Data) -> PushEntitlementStatus {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any] else { return .unknown }
        guard let value = entitlements["aps-environment"] as? String else { return .absent }
        return .present(value == "production" ? .production : .sandbox)
    }

    /// `registerForRemoteNotifications` fails with this message when the
    /// signing profile has no push entitlement.
    static func isMissingEntitlementError(_ error: Error) -> Bool {
        let text = (error as NSError).localizedDescription.lowercased()
        return text.contains("aps-environment")
    }
}

/// What the signed-in host says about a push service. Only an explicit
/// capability response counts as support; nothing is inferred.
enum HostPushCapability: Equatable, Sendable {
    case unknown
    case unavailable
    case available(pluginVersion: String?)
}

enum NotificationDeliveryState: Equatable, Sendable {
    case ready
    case missingSigningEntitlement
    case permissionNotRequested
    case permissionDenied
    case hostPluginUnavailable
    case unpaired
    case relayError(String)
}

enum NotificationReadiness {
    /// The first unmet prerequisite for background delivery, in the order
    /// a user would have to fix them.
    static func evaluate(permission: NotificationPermission, entitlement: PushEntitlementStatus,
                         host: HostPushCapability, paired: Bool, tokenRegistered: Bool,
                         relayError: String?) -> NotificationDeliveryState {
        if case .present = entitlement {} else { return .missingSigningEntitlement }
        if permission == .denied { return .permissionDenied }
        if permission == .notDetermined { return .permissionNotRequested }
        guard case .available = host else { return .hostPluginUnavailable }
        guard paired else { return .unpaired }
        if let relayError { return .relayError(relayError) }
        guard tokenRegistered else { return .relayError("The host has not confirmed this iPhone's current push token.") }
        return .ready
    }

    static func summary(_ state: NotificationDeliveryState) -> String {
        switch state {
        case .ready: "Ready. The paired host can notify this iPhone while Coco is closed."
        case .missingSigningEntitlement: "This build is not signed for Apple push notifications. It needs a paid Apple Developer team, a push-enabled App ID and a provisioning profile with the aps-environment entitlement."
        case .permissionNotRequested: "Coco has not asked for notification permission yet."
        case .permissionDenied: "Notifications are turned off for Coco in iOS Settings."
        case .hostPluginUnavailable: "The signed-in Hermes host does not offer a push service. Hermes does not include one; it needs a push plugin on the host that delivers through your own Apple push key."
        case .unpaired: "This iPhone is not paired for background notifications with this host and profile."
        case .relayError(let message): message
        }
    }
}

// MARK: - Content

/// Lock-screen text built from a notification's kind and the user's privacy
/// mode. Default payloads carry no message text; a title or preview is only
/// shown when the payload provides one and the mode allows it.
enum NotificationContentFormatter {
    static let previewLimit = 180

    static func genericBody(_ kind: NotificationEventKind) -> String {
        switch kind {
        case .completion: "Your agent has finished."
        case .approval: "Your agent needs your approval. Open Coco to review it."
        case .clarify: "Your agent has a question for you."
        case .routine: "A scheduled routine has run."
        }
    }

    static func format(kind: NotificationEventKind, title: String?, preview: String?,
                       privacy: LockScreenPrivacyMode) -> (title: String, body: String) {
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).truncated(to: 60)
        let cleanPreview = preview?.trimmingCharacters(in: .whitespacesAndNewlines).truncated(to: previewLimit)
        switch privacy {
        case .redacted:
            return ("Coco", genericBody(kind))
        case .titleOnly:
            return (cleanTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Coco", genericBody(kind))
        case .full:
            // Approvals never preview the requested command on the lock screen.
            let body = kind == .approval ? genericBody(kind)
                : (cleanPreview.flatMap { $0.isEmpty ? nil : $0 } ?? genericBody(kind))
            return (cleanTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Coco", body)
        }
    }
}

enum NotificationIngestOutcome: Equatable {
    case present(title: String, body: String, route: NotificationRoute)
    case duplicate
    case categoryDisabled
    case rejected(NotificationRouteRejection)
}

// MARK: - Service

@MainActor
final class NotificationService: ObservableObject {
    static let shared = NotificationService()
    static let pluginPath = "api/plugins/coco-push/"

    let store: NotificationPairingStore
    @Published private(set) var permission: NotificationPermission = .notDetermined
    @Published private(set) var entitlement: PushEntitlementStatus
    @Published private(set) var hostCapability: HostPushCapability = .unknown
    @Published private(set) var relayError: String?
    @Published private(set) var busy = false
    /// The latest tapped notification, verified against the signed-in scope.
    /// The app shell opens it through the same paths as in-app navigation.
    @Published var pendingDecision: NotificationRouteDecision?
    /// Read by the delegate bridge, which has no connection of its own.
    private(set) var activeScope: NotificationScope?

    init(store: NotificationPairingStore? = nil, entitlement: PushEntitlementStatus = .probe()) {
        self.store = store ?? NotificationPairingStore()
        self.entitlement = entitlement
    }

    func state(for scope: NotificationScope?) -> NotificationDeliveryState {
        let pairing = store.pairing(for: scope)
        return NotificationReadiness.evaluate(
            permission: permission, entitlement: entitlement, host: hostCapability,
            paired: pairing != nil,
            tokenRegistered: pairing?.registeredToken != nil && pairing?.registeredToken == store.state.deviceToken,
            relayError: relayError)
    }

    // MARK: Lifecycle

    func didFinishLaunching() {
        let center = UNUserNotificationCenter.current()
        let review = UNNotificationAction(identifier: NotificationDeepLinkRouter.reviewAction, title: "Review in Coco",
                                          options: [.foreground, .authenticationRequired])
        center.setNotificationCategories([UNNotificationCategory(
            identifier: NotificationDeepLinkRouter.approvalCategory, actions: [review],
            intentIdentifiers: [], options: [])])
        Task { await refreshPermission() }
        // Re-register only when a pairing exists, so a token is never
        // requested for a user who has not opted in.
        if !store.state.pairings.isEmpty, case .present = entitlement {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func refreshPermission() async {
        permission = NotificationPermission(await UNUserNotificationCenter.current().notificationSettings().authorizationStatus)
    }

    func didRegister(deviceToken: Data) {
        let environment: APNsEnvironment
        if case .present(let value) = entitlement { environment = value } else { environment = .sandbox }
        if store.recordDeviceToken(deviceToken, environment: environment) == .invalid {
            relayError = "iOS returned a push token Coco could not use."
        }
    }

    func didFailToRegister(_ error: Error) {
        if PushEntitlementStatus.isMissingEntitlementError(error) { entitlement = .absent }
        store.invalidateDeviceToken()
    }

    func setActiveScope(_ scope: NotificationScope?) { activeScope = scope }

    // MARK: Incoming

    /// Applies deduplication, the scope check and the user's category and
    /// privacy choices to an incoming payload.
    func ingest(userInfo: [AnyHashable: Any], now: Date = Date()) -> NotificationIngestOutcome {
        let decision = NotificationDeepLinkRouter.decide(NotificationDeepLinkRouter.route(userInfo: userInfo),
                                                         activeScope: activeScope, isPaired: store.isPaired, now: now)
        let route: NotificationRoute
        switch decision {
        case .rejected(.wrongProfile), .rejected(.notSignedIn):
            // Delivered for a paired scope that is not on screen: still
            // deduplicated and filtered, but never opened in this scope.
            guard case .success(let parsed) = NotificationDeepLinkRouter.route(userInfo: userInfo),
                  store.isPaired(parsed.scope) else { return .rejected(.unpaired) }
            route = parsed
        case .rejected(let reason): return .rejected(reason)
        case .open(let value), .approvalExpired(let value): route = value
        }
        let preferences = store.preferences(for: route.scope)
        guard preferences.allows(route.kind.category) else { return .categoryDisabled }
        // Without an event ID a payload cannot be deduplicated, so it is refused.
        guard let eventID = route.eventID else { return .rejected(.malformed) }
        guard store.admit(eventID: eventID, scope: route.scope, now: now) else { return .duplicate }
        let body = userInfo[NotificationDeepLinkRouter.payloadKey] as? [String: Any]
        let text = NotificationContentFormatter.format(kind: route.kind, title: body?["title"] as? String,
                                                       preview: body?["preview"] as? String,
                                                       privacy: preferences.lockScreenPrivacy)
        return .present(title: text.title, body: text.body, route: route)
    }

    func presentationOptions(userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        // Coco's own local reply alerts carry no route payload and keep their
        // existing behaviour.
        guard userInfo[NotificationDeepLinkRouter.payloadKey] != nil else { return [.banner, .list, .sound] }
        if case .present = ingest(userInfo: userInfo) { return [.banner, .list, .sound] }
        return []
    }

    func handleResponse(actionIdentifier: String, userInfo: [AnyHashable: Any]) {
        guard userInfo[NotificationDeepLinkRouter.payloadKey] != nil else { return }
        pendingDecision = NotificationDeepLinkRouter.decide(actionIdentifier: actionIdentifier, userInfo: userInfo,
                                                            activeScope: activeScope, isPaired: store.isPaired)
    }

    // MARK: Host

    /// One side-effect-free read of the host's push capability.
    func refreshHostCapability(connection: HermesConnection) async {
        guard let server = connection.server, connection.state == .connected else {
            hostCapability = .unknown; return
        }
        let generation = connection.authenticationGeneration
        do {
            let (data, response) = try await connection.signedRequest(path: Self.pluginPath + "capabilities")
            guard connection.server == server, connection.authenticationGeneration == generation else { return }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { hostCapability = .unavailable; return }
            guard status == 200, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let routes = object["routes"] as? [String], routes.contains("pairing") else {
                hostCapability = .unknown; return
            }
            hostCapability = .available(pluginVersion: object["plugin_version"] as? String)
        } catch {
            guard connection.server == server else { return }
            hostCapability = .unknown
        }
    }

    /// Asks the host to forget this iPhone's registration and removes the
    /// local pairing. The local removal happens even if the host cannot be
    /// reached, and the result says which one happened.
    func unpair(_ scope: NotificationScope, connection: HermesConnection) async -> String {
        guard !busy else { return "" }
        busy = true
        defer { busy = false }
        guard let removed = store.unpair(scope) else { return "This iPhone was not paired." }
        relayError = nil
        guard case .available = hostCapability, NotificationScope(server: connection.server) == scope else {
            return "Removed on this iPhone. The host was not contacted, so it may still hold a registration until it expires."
        }
        do {
            let (_, response) = try await connection.signedRequest(
                path: Self.pluginPath + "pairing/" + removed.pairingID, method: "DELETE")
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<300).contains(status) || status == 404
                ? "Unpaired. The host confirmed the registration was removed."
                : "Removed on this iPhone. The host did not confirm removal."
        } catch {
            return "Removed on this iPhone. The host could not be reached to confirm removal."
        }
    }
}

// MARK: - App delegate bridge

final class CocoAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        MainActor.assumeIsolated { NotificationService.shared.didFinishLaunching() }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { NotificationService.shared.didRegister(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MainActor.assumeIsolated { NotificationService.shared.didFailToRegister(error) }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let userInfo = notification.request.content.userInfo
        nonisolated(unsafe) let info = userInfo
        Task { @MainActor in
            completionHandler(NotificationService.shared.presentationOptions(userInfo: info))
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let action = response.actionIdentifier
        nonisolated(unsafe) let info = response.notification.request.content.userInfo
        Task { @MainActor in
            NotificationService.shared.handleResponse(actionIdentifier: action, userInfo: info)
            completionHandler()
        }
    }
}
