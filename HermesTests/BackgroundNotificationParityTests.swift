import XCTest
import UserNotifications
@testable import Hermes

@MainActor
final class BackgroundNotificationParityTests: XCTestCase {
    private let scopeA = NotificationScope(installationID: "install-a", profileID: "default")!
    private let scopeB = NotificationScope(installationID: "install-a", profileID: "work")!
    private let otherInstall = NotificationScope(installationID: "install-b", profileID: "default")!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeStore(_ storage: InMemoryNotificationStorage = InMemoryNotificationStorage()) -> NotificationPairingStore {
        NotificationPairingStore(storage: storage)
    }

    private func token(_ byte: UInt8, count: Int = 32) -> Data { Data(repeating: byte, count: count) }

    private func payload(kind: String = "completion", install: String = "install-a", profile: String = "default",
                         session: String? = "session-1", approval: String? = nil, task: String? = nil,
                         job: String? = nil, event: String? = "event-1", expires: Double? = nil,
                         version: Int = 1, title: String? = nil, preview: String? = nil) -> [AnyHashable: Any] {
        var body: [String: Any] = ["v": version, "kind": kind, "install_id": install, "profile": profile]
        body["session_id"] = session
        body["approval_id"] = approval
        body["task_id"] = task
        body["job_id"] = job
        body["event_id"] = event
        body["expires_at"] = expires
        body["title"] = title
        body["preview"] = preview
        return ["aps": ["content-available": 1], "coco": body]
    }

    private func makeService(paired scopes: [NotificationScope], active: NotificationScope?) -> NotificationService {
        let store = makeStore()
        for scope in scopes { store.pair(scope: scope, pairingID: "pair-\(scope.profileID)", pluginVersion: "0.1.0", now: now) }
        let service = NotificationService(store: store, entitlement: .unknown)
        service.setActiveScope(active)
        return service
    }

    // MARK: Scope

    func testScopeFailsClosedWithoutInstallationIDAndKeysAreCollisionFree() {
        XCTAssertNil(NotificationScope(installationID: nil, profileID: "default"))
        XCTAssertNil(NotificationScope(installationID: "  ", profileID: "default"))
        XCTAssertNil(NotificationScope(installationID: "install-a", profileID: "bad/profile"))
        XCTAssertNil(NotificationScope(server: StoredHermesServer(address: "https://one.example", username: "a",
                                                                 password: "fixture", installID: nil, version: nil, profile: "default")))
        let one = NotificationScope(installationID: "a:1", profileID: "2")!
        let two = NotificationScope(installationID: "a", profileID: "1:2")!
        XCTAssertNotEqual(one.key, two.key)
        let fromServer = NotificationScope(server: StoredHermesServer(address: "https://one.example", username: "a", password: "fixture",
                                                                      installID: "install-a", version: nil, profile: nil))
        XCTAssertEqual(fromServer, scopeA)
    }

    // MARK: Deduplication

    func testDuplicateEventsAreAdmittedOncePerScopeAndSurviveRelaunch() {
        let storage = InMemoryNotificationStorage()
        let first = makeStore(storage)
        XCTAssertTrue(first.admit(eventID: "event-1", scope: scopeA, now: now))
        XCTAssertFalse(first.admit(eventID: "event-1", scope: scopeA, now: now.addingTimeInterval(5)))
        XCTAssertTrue(first.admit(eventID: "event-1", scope: scopeB, now: now), "Another profile is a separate scope")
        XCTAssertTrue(first.admit(eventID: "event-2", scope: scopeA, now: now))
        let relaunched = makeStore(storage)
        XCTAssertFalse(relaunched.admit(eventID: "event-1", scope: scopeA, now: now.addingTimeInterval(60)))
    }

    func testDeduplicationExpiresAfterLifetimeAndIsBounded() {
        let store = makeStore()
        XCTAssertTrue(store.admit(eventID: "old", scope: scopeA, now: now))
        XCTAssertTrue(store.admit(eventID: "old", scope: scopeA,
                                  now: now.addingTimeInterval(NotificationPairingStore.dedupeLifetime + 1)))
        for index in 0..<(NotificationPairingStore.dedupeCapacity + 20) {
            _ = store.admit(eventID: "bulk-\(index)", scope: scopeA, now: now)
        }
        XCTAssertEqual(store.state.seenEvents.count, NotificationPairingStore.dedupeCapacity)
        XCTAssertFalse(store.admit(eventID: "", scope: scopeA, now: now))
        XCTAssertFalse(store.admit(eventID: String(repeating: "x", count: 200), scope: scopeA, now: now))
    }

    func testIngestPresentsOnceAndRefusesEventsWithoutIDs() {
        let service = makeService(paired: [scopeA], active: scopeA)
        guard case .present = service.ingest(userInfo: payload(), now: now) else { return XCTFail("First delivery shown") }
        XCTAssertEqual(service.ingest(userInfo: payload(), now: now), .duplicate)
        XCTAssertEqual(service.ingest(userInfo: payload(event: nil), now: now), .rejected(.malformed))
    }

    // MARK: Privacy

    func testLockScreenRedactionAcrossModes() {
        let redacted = NotificationContentFormatter.format(kind: .completion, title: "Tax return", preview: "Your refund is 420", privacy: .redacted)
        XCTAssertEqual(redacted.title, "Coco")
        XCTAssertFalse(redacted.body.contains("refund"))
        let titleOnly = NotificationContentFormatter.format(kind: .completion, title: "Tax return", preview: "Your refund is 420", privacy: .titleOnly)
        XCTAssertEqual(titleOnly.title, "Tax return")
        XCTAssertFalse(titleOnly.body.contains("refund"))
        let full = NotificationContentFormatter.format(kind: .completion, title: "Tax return", preview: "Your refund is 420", privacy: .full)
        XCTAssertEqual(full.body, "Your refund is 420")
        let longPreview = NotificationContentFormatter.format(kind: .completion, title: nil, preview: String(repeating: "word ", count: 100), privacy: .full)
        XCTAssertLessThanOrEqual(longPreview.body.count, NotificationContentFormatter.previewLimit + 1)
        XCTAssertEqual(longPreview.title, "Coco")
        let approval = NotificationContentFormatter.format(kind: .approval, title: "Deploy", preview: "rm -rf /tmp/build", privacy: .full)
        XCTAssertFalse(approval.body.contains("rm -rf"), "Approval commands never reach the lock screen")
    }

    func testIngestUsesScopePrivacyAndCategoryPreferences() {
        let service = makeService(paired: [scopeA], active: scopeA)
        XCTAssertEqual(service.store.preferences(for: scopeA).lockScreenPrivacy, .redacted, "Default is private")
        if case .present(let title, let body, _) = service.ingest(userInfo: payload(event: "e1", title: "Plan", preview: "Secret text"), now: now) {
            XCTAssertEqual(title, "Coco")
            XCTAssertFalse(body.contains("Secret"))
        } else { XCTFail("Expected a redacted presentation") }
        service.store.setPrivacy(.full, for: scopeA)
        if case .present(_, let body, _) = service.ingest(userInfo: payload(event: "e2", preview: "Visible text"), now: now) {
            XCTAssertEqual(body, "Visible text")
        } else { XCTFail("Expected a full presentation") }
        service.store.setCategory(.taskCompletion, enabled: false, for: scopeA)
        XCTAssertEqual(service.ingest(userInfo: payload(event: "e3"), now: now), .categoryDisabled)
        XCTAssertTrue(service.store.preferences(for: scopeB).allows(.taskCompletion), "Preferences are per scope")
    }

    // MARK: Token lifecycle

    func testTokenLifecycleDetectsRotationAndStaleRegistrations() {
        let storage = InMemoryNotificationStorage()
        let store = makeStore(storage)
        XCTAssertEqual(store.recordDeviceToken(token(1, count: 4), environment: .sandbox), .invalid)
        XCTAssertNil(store.state.deviceToken)
        XCTAssertEqual(store.recordDeviceToken(token(1), environment: .sandbox), .first)
        XCTAssertEqual(store.recordDeviceToken(token(1), environment: .sandbox), .unchanged)
        store.pair(scope: scopeA, pairingID: "pair-a", pluginVersion: nil, now: now)
        XCTAssertEqual(store.staleRegistrations(), [scopeA], "A new pairing has not confirmed a token yet")
        store.markRegistered(store.state.deviceToken!, for: scopeA)
        XCTAssertEqual(store.staleRegistrations(), [])
        XCTAssertEqual(store.recordDeviceToken(token(2), environment: .sandbox), .rotated)
        XCTAssertEqual(store.staleRegistrations(), [scopeA], "The host still holds the rotated-away token")
        let stale = APNsDeviceToken(data: token(1), environment: .sandbox)!
        store.markRegistered(stale, for: scopeA)
        XCTAssertEqual(store.staleRegistrations(), [scopeA], "Confirming a stale token never clears staleness")
        store.markRegistered(store.state.deviceToken!, for: scopeA)
        XCTAssertEqual(store.pairing(for: scopeA)?.registeredToken?.hex, APNsDeviceToken(data: token(2), environment: .sandbox)!.hex)
        XCTAssertEqual(store.staleRegistrations(), [])
        XCTAssertEqual(store.recordDeviceToken(token(2), environment: .production), .environmentChanged)
        XCTAssertEqual(store.staleRegistrations(), [scopeA], "A token from another APNs environment must be re-registered")
        store.invalidateDeviceToken()
        XCTAssertNil(store.state.deviceToken)
        XCTAssertNil(NotificationPairingStore(storage: storage).state.deviceToken, "Invalidation persists")
    }

    // MARK: Pairing

    func testPairingIsScopedAndRevocationLeavesOtherScopesIntact() {
        let storage = InMemoryNotificationStorage()
        let store = makeStore(storage)
        XCTAssertNil(store.pair(scope: scopeA, pairingID: "bad id", pluginVersion: nil, now: now))
        store.pair(scope: scopeA, pairingID: "pair-a", pluginVersion: "0.1.0", now: now)
        store.pair(scope: otherInstall, pairingID: "pair-other", pluginVersion: nil, now: now)
        XCTAssertTrue(store.isPaired(scopeA))
        XCTAssertFalse(store.isPaired(scopeB), "Another profile on the same installation is not implicitly paired")
        _ = store.admit(eventID: "e1", scope: scopeA, now: now)
        _ = store.admit(eventID: "e1", scope: otherInstall, now: now)
        let removed = store.unpair(scopeA)
        XCTAssertEqual(removed?.pairingID, "pair-a")
        XCTAssertFalse(store.isPaired(scopeA))
        XCTAssertTrue(store.isPaired(otherInstall))
        XCTAssertEqual(store.state.seenEvents.count, 1)
        XCTAssertNil(store.unpair(scopeA))
        let reloaded = NotificationPairingStore(storage: storage)
        XCTAssertFalse(reloaded.isPaired(scopeA))
        XCTAssertEqual(reloaded.pairing(for: otherInstall)?.pairingID, "pair-other")
    }

    func testUnpairedScopeIsRejected() {
        let service = makeService(paired: [], active: scopeA)
        XCTAssertEqual(service.ingest(userInfo: payload(), now: now), .rejected(.unpaired))
        XCTAssertEqual(NotificationDeepLinkRouter.decide(NotificationDeepLinkRouter.route(userInfo: payload()),
                                                         activeScope: scopeA, isPaired: { _ in false }, now: now),
                       .rejected(.unpaired))
    }

    // MARK: Deep links

    func testPayloadAndURLRouteToExactTargets() throws {
        let approval = NotificationDeepLinkRouter.route(userInfo: payload(kind: "approval", approval: "appr-1"))
        XCTAssertEqual(try approval.get().target, .approval(sessionID: "session-1", approvalID: "appr-1"))
        XCTAssertEqual(try NotificationDeepLinkRouter.route(userInfo: payload(task: "task-9")).get().target,
                       .task(taskID: "task-9", sessionID: "session-1"))
        XCTAssertEqual(try NotificationDeepLinkRouter.route(userInfo: payload(kind: "routine", session: nil, job: "job-3")).get().target,
                       .routine(jobID: "job-3"))
        let url = URL(string: "coco://notification?v=1&kind=clarify&install=install-a&profile=default&session=s-2&event=e-2")!
        let parsed = try? NotificationDeepLinkRouter.route(url: url).get()
        XCTAssertEqual(parsed?.target, .conversation(sessionID: "s-2"))
        XCTAssertEqual(parsed?.scope, scopeA)
        XCTAssertEqual(parsed?.eventID, "e-2")
    }

    func testMalformedAndUnsupportedLinksAreRejected() {
        func failure(_ result: Result<NotificationRoute, NotificationRouteRejection>) -> NotificationRouteRejection? {
            if case .failure(let reason) = result { return reason }
            return nil
        }
        XCTAssertEqual(failure(NotificationDeepLinkRouter.route(userInfo: ["aps": [:]])), .malformed)
        XCTAssertEqual(failure(NotificationDeepLinkRouter.route(userInfo: payload(version: 2))), .unsupportedVersion)
        XCTAssertEqual(failure(NotificationDeepLinkRouter.route(userInfo: payload(kind: "approval"))), .malformed, "Approval needs an approval ID")
        XCTAssertEqual(failure(NotificationDeepLinkRouter.route(userInfo: payload(session: "../etc"))), .malformed)
        XCTAssertEqual(failure(NotificationDeepLinkRouter.route(userInfo: payload(install: ""))), .malformed)
        XCTAssertEqual(failure(NotificationDeepLinkRouter.route(url: URL(string: "https://notification?v=1")!)), .malformed)
        XCTAssertEqual(failure(NotificationDeepLinkRouter.route(url: URL(string:
            "coco://notification?v=1&kind=completion&install=install-a&install=install-b&profile=default&session=s")!)), .malformed)
    }

    func testCrossProfileAndCrossInstallationRoutesAreNeverOpened() {
        let paired: (NotificationScope) -> Bool = { _ in true }
        let workRoute = NotificationDeepLinkRouter.route(userInfo: payload(profile: "work"))
        XCTAssertEqual(NotificationDeepLinkRouter.decide(workRoute, activeScope: scopeA, isPaired: paired, now: now),
                       .rejected(.wrongProfile(expected: "default", received: "work")))
        let otherRoute = NotificationDeepLinkRouter.route(userInfo: payload(install: "install-b"))
        XCTAssertEqual(NotificationDeepLinkRouter.decide(otherRoute, activeScope: scopeA, isPaired: paired, now: now),
                       .rejected(.wrongInstallation))
        XCTAssertEqual(NotificationDeepLinkRouter.decide(otherRoute, activeScope: nil, isPaired: paired, now: now),
                       .rejected(.notSignedIn))
        guard case .open(let route) = NotificationDeepLinkRouter.decide(workRoute, activeScope: scopeB, isPaired: paired, now: now) else {
            return XCTFail("The matching scope opens")
        }
        XCTAssertEqual(route.scope, scopeB)
    }

    func testExpiredApprovalOpensConversationWithoutApprovalAffordance() {
        let paired: (NotificationScope) -> Bool = { _ in true }
        let expired = NotificationDeepLinkRouter.route(userInfo: payload(kind: "approval", approval: "appr-1",
                                                                         expires: now.timeIntervalSince1970 - 1))
        let decision = NotificationDeepLinkRouter.decide(expired, activeScope: scopeA, isPaired: paired, now: now)
        guard case .approvalExpired(let route) = decision else { return XCTFail("Expected expired approval") }
        XCTAssertEqual(route.target, .conversation(sessionID: "session-1"))
        XCTAssertNotNil(decision.userMessage)
        let live = NotificationDeepLinkRouter.route(userInfo: payload(kind: "approval", approval: "appr-1",
                                                                      expires: now.timeIntervalSince1970 + 60))
        guard case .open(let open) = NotificationDeepLinkRouter.decide(live, activeScope: scopeA, isPaired: paired, now: now) else {
            return XCTFail("Live approval opens for review")
        }
        XCTAssertEqual(open.target, .approval(sessionID: "session-1", approvalID: "appr-1"))
    }

    func testNotificationActionsNeverApproveDirectly() {
        let info = payload(kind: "approval", approval: "appr-1")
        for action in [NotificationDeepLinkRouter.reviewAction, UNNotificationDefaultActionIdentifier, "approve", "coco.action.approve", "deny"] {
            let decision = NotificationDeepLinkRouter.decide(actionIdentifier: action, userInfo: info,
                                                             activeScope: scopeA, isPaired: { _ in true }, now: now)
            XCTAssertEqual(decision, .open(try! NotificationDeepLinkRouter.route(userInfo: info).get()),
                           "\(action) only opens the review surface")
        }
        XCTAssertNil(NotificationDeepLinkRouter.decide(actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: info,
                                                       activeScope: scopeA, isPaired: { _ in true }, now: now))
        let service = makeService(paired: [scopeA], active: scopeA)
        service.handleResponse(actionIdentifier: "approve", userInfo: info)
        guard case .open(let route) = service.pendingDecision else { return XCTFail("Tap is routed, not executed") }
        XCTAssertEqual(route.target, .approval(sessionID: "session-1", approvalID: "appr-1"))
    }

    // MARK: Permission and configuration

    func testDeniedPermissionSuppressesPresentationState() {
        XCTAssertFalse(NotificationPermission(.denied).allowsDelivery)
        XCTAssertFalse(NotificationPermission(.notDetermined).allowsDelivery)
        XCTAssertTrue(NotificationPermission(.provisional).allowsDelivery)
        XCTAssertTrue(NotificationPermission(.ephemeral).allowsDelivery)
        XCTAssertEqual(NotificationReadiness.evaluate(permission: .denied, entitlement: .present(.sandbox),
                                                      host: .available(pluginVersion: nil), paired: true,
                                                      tokenRegistered: true, relayError: nil), .permissionDenied)
        XCTAssertEqual(NotificationReadiness.evaluate(permission: .notDetermined, entitlement: .present(.sandbox),
                                                      host: .available(pluginVersion: nil), paired: true,
                                                      tokenRegistered: true, relayError: nil), .permissionNotRequested)
    }

    func testDeliveryBlockerStatesInPrerequisiteOrder() {
        func state(_ entitlement: PushEntitlementStatus = .present(.sandbox), _ permission: NotificationPermission = .authorized,
                   _ host: HostPushCapability = .available(pluginVersion: "0.1.0"), paired: Bool = true,
                   registered: Bool = true, relay: String? = nil) -> NotificationDeliveryState {
            NotificationReadiness.evaluate(permission: permission, entitlement: entitlement, host: host,
                                           paired: paired, tokenRegistered: registered, relayError: relay)
        }
        XCTAssertEqual(state(.absent), .missingSigningEntitlement)
        XCTAssertEqual(state(.unknown), .missingSigningEntitlement, "Unknown signing is never reported as ready")
        XCTAssertEqual(state(.absent, .denied, .unavailable, paired: false), .missingSigningEntitlement)
        XCTAssertEqual(state(.present(.sandbox), .authorized, .unavailable), .hostPluginUnavailable)
        XCTAssertEqual(state(.present(.sandbox), .authorized, .unknown), .hostPluginUnavailable)
        XCTAssertEqual(state(paired: false), .unpaired)
        XCTAssertEqual(state(relay: "Relay outage"), .relayError("Relay outage"))
        if case .relayError = state(registered: false) {} else { XCTFail("Unconfirmed token is not ready") }
        XCTAssertEqual(state(), .ready)
        for blocker in [NotificationDeliveryState.missingSigningEntitlement, .hostPluginUnavailable, .unpaired, .permissionDenied] {
            XCTAssertFalse(NotificationReadiness.summary(blocker).isEmpty)
        }
        XCTAssertTrue(NotificationReadiness.summary(.missingSigningEntitlement).contains("aps-environment"))
    }

    func testEntitlementDetectionFromProvisioningProfileAndRegistrationError() {
        func profile(_ entitlements: String) -> Data {
            Data(("garbage-cms-header<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>"
                  + "<key>Entitlements</key><dict>\(entitlements)</dict></dict></plist>trailer").utf8)
        }
        XCTAssertEqual(PushEntitlementStatus.fromProvisioningProfile(profile("<key>get-task-allow</key><true/>")), .absent)
        XCTAssertEqual(PushEntitlementStatus.fromProvisioningProfile(
            profile("<key>aps-environment</key><string>development</string>")), .present(.sandbox))
        XCTAssertEqual(PushEntitlementStatus.fromProvisioningProfile(
            profile("<key>aps-environment</key><string>production</string>")), .present(.production))
        XCTAssertEqual(PushEntitlementStatus.fromProvisioningProfile(Data("not a profile".utf8)), .unknown)
        let error = NSError(domain: NSCocoaErrorDomain, code: 3000,
                            userInfo: [NSLocalizedDescriptionKey: "no valid \u{201C}aps-environment\u{201D} entitlement string found for application"])
        XCTAssertTrue(PushEntitlementStatus.isMissingEntitlementError(error))
        let service = NotificationService(store: makeStore(), entitlement: .unknown)
        service.didFailToRegister(error)
        XCTAssertEqual(service.entitlement, .absent)
        XCTAssertEqual(service.state(for: scopeA), .missingSigningEntitlement)
    }
}
