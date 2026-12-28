import Foundation
import LocalAuthentication
import SwiftUI
import UIKit

// MARK: - Optional in-app lock
//
// A second, optional layer on top of iOS's own app lock and data protection.
// It conceals what Coco shows on screen (cold launch, return after a timeout,
// app-switcher snapshots) and holds notification routes until the person is
// verified. It is not a cryptographic gate: the saved connection keeps its
// device-only Keychain class so background reconnection still works, and no
// secret, passcode or biometric data is stored by Coco. Only the on/off
// preference and the timeout live in UserDefaults.

/// How long Coco may stay in the background before the lock is required again.
enum AppLockTimeout: Int, CaseIterable, Identifiable, Equatable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900

    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }

    var label: String {
        switch self {
        case .immediately: "Immediately"
        case .oneMinute: "After 1 minute"
        case .fiveMinutes: "After 5 minutes"
        case .fifteenMinutes: "After 15 minutes"
        }
    }
}

enum AppLockUnavailableReason: Equatable {
    /// No device passcode: iOS cannot verify the owner at all.
    case noPasscode
    /// LocalAuthentication is unavailable for another reason.
    case notAvailable
}

enum AppLockBiometry: Equatable {
    case faceID, touchID, opticID, passcodeOnly

    var unlockTitle: String {
        switch self {
        case .faceID: "Unlock with Face ID"
        case .touchID: "Unlock with Touch ID"
        case .opticID: "Unlock with Optic ID"
        case .passcodeOnly: "Unlock with passcode"
        }
    }

    var symbol: String {
        switch self {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .passcodeOnly: "lock.fill"
        }
    }

    var name: String {
        switch self {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        case .passcodeOnly: "your passcode"
        }
    }
}

enum AppLockAvailability: Equatable {
    case available(AppLockBiometry)
    case unavailable(AppLockUnavailableReason)

    var isAvailable: Bool { if case .available = self { true } else { false } }
    var biometry: AppLockBiometry {
        if case .available(let kind) = self { kind } else { .passcodeOnly }
    }
}

enum AppLockAuthResult: Equatable {
    case success
    case cancelled
    case failed
    case lockedOut
    case unavailable(AppLockUnavailableReason)
}

/// The system authenticator is injected so the state machine and manager are
/// testable without presenting a real biometric prompt.
@MainActor
protocol AppLockAuthenticating {
    func availability() -> AppLockAvailability
    func authenticate(reason: String) async -> AppLockAuthResult
}

/// `deviceOwnerAuthentication`: biometrics with the device passcode as the
/// system-provided fallback. The prompt is Apple's own, so VoiceOver and
/// Switch Control work without a custom biometric interface.
struct SystemAppLockAuthenticator: AppLockAuthenticating {
    nonisolated init() {}

    func availability() -> AppLockAvailability {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if let error, error.domain == LAErrorDomain, error.code == LAError.Code.passcodeNotSet.rawValue {
                return .unavailable(.noPasscode)
            }
            return .unavailable(.notAvailable)
        }
        switch context.biometryType {
        case .faceID: return .available(.faceID)
        case .touchID: return .available(.touchID)
        case .opticID: return .available(.opticID)
        default: return .available(.passcodeOnly)
        }
    }

    func authenticate(reason: String) async -> AppLockAuthResult {
        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        context.localizedFallbackTitle = "Use Passcode"
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) ? .success : .failed
        } catch let error as LAError {
            return Self.map(error.code)
        } catch {
            return .failed
        }
    }

    /// A failed or cancelled evaluation never falls through to unlocked.
    nonisolated static func map(_ code: LAError.Code) -> AppLockAuthResult {
        switch code {
        case .userCancel, .systemCancel, .appCancel, .userFallback, .notInteractive:
            return .cancelled
        case .biometryLockout:
            return .lockedOut
        case .passcodeNotSet:
            return .unavailable(.noPasscode)
        case .biometryNotAvailable, .biometryNotEnrolled:
            return .unavailable(.notAvailable)
        default:
            return .failed
        }
    }
}

/// The pure lock policy. Time is a monotonic reading supplied by the caller,
/// so a wall-clock change cannot shorten the timeout.
struct AppLockMachine: Equatable {
    enum Phase: Equatable {
        case disabled
        case unlocked
        case locked
        case authenticating
        case lockedOut
        case unavailable(AppLockUnavailableReason)
    }

    enum Notice: Equatable {
        case cancelled, failed, lockedOut, unavailable(AppLockUnavailableReason)
    }

    private(set) var enabled: Bool
    var timeout: AppLockTimeout
    private(set) var phase: Phase
    private(set) var notice: Notice?
    private(set) var backgroundedAt: TimeInterval?
    /// One automatic prompt per lock. After a cancel or failure the person
    /// retries explicitly; prompts never loop.
    private(set) var autoPromptArmed: Bool

    /// Cold launch: an enabled lock always starts locked.
    init(enabled: Bool, timeout: AppLockTimeout) {
        self.enabled = enabled
        self.timeout = timeout
        phase = enabled ? .locked : .disabled
        autoPromptArmed = enabled
    }

    /// True whenever protected content must not be visible or reachable.
    var concealsContent: Bool { enabled && phase != .unlocked }

    /// The app-switcher curtain: shown whenever the lock is enabled and the
    /// scene is not active, as well as while locked.
    func showsCurtain(sceneActive: Bool) -> Bool { enabled && (!sceneActive || concealsContent) }

    func shouldAutoPrompt(sceneActive: Bool) -> Bool {
        sceneActive && autoPromptArmed && phase == .locked
    }

    mutating func didEnterBackground(at now: TimeInterval) {
        guard enabled else { return }
        if phase == .unlocked {
            backgroundedAt = now
            if timeout == .immediately { lock() }
        }
    }

    mutating func didBecomeActive(at now: TimeInterval) {
        guard enabled, phase == .unlocked, let since = backgroundedAt else { return }
        backgroundedAt = nil
        // A clock that appears to run backwards is treated as expired.
        if now < since || now - since >= timeout.seconds { lock() }
    }

    mutating func lock() {
        guard enabled else { return }
        phase = .locked
        notice = nil
        backgroundedAt = nil
        autoPromptArmed = true
    }

    /// Returns false when a prompt is already showing or nothing is locked.
    mutating func beginAuthentication() -> Bool {
        switch phase {
        case .locked, .lockedOut, .unavailable:
            phase = .authenticating
            autoPromptArmed = false
            notice = nil
            return true
        case .disabled, .unlocked, .authenticating:
            return false
        }
    }

    mutating func finishAuthentication(_ result: AppLockAuthResult) {
        guard phase == .authenticating else { return }
        switch result {
        case .success:
            phase = enabled ? .unlocked : .disabled
            notice = nil
            backgroundedAt = nil
        case .cancelled:
            phase = .locked; notice = .cancelled
        case .failed:
            phase = .locked; notice = .failed
        case .lockedOut:
            phase = .lockedOut; notice = .lockedOut
        case .unavailable(let reason):
            phase = .unavailable(reason); notice = .unavailable(reason)
        }
    }

    /// Enabling follows a successful authentication, so the session is unlocked.
    mutating func enable() {
        enabled = true
        phase = .unlocked
        notice = nil
        backgroundedAt = nil
        autoPromptArmed = false
    }

    mutating func disable() {
        enabled = false
        phase = .disabled
        notice = nil
        backgroundedAt = nil
        autoPromptArmed = false
    }
}

/// Holds the latest notification or deep-link route while Coco is locked and
/// releases it only after a successful unlock. Older routes are replaced, not
/// queued, so an unlock never replays a burst of navigation.
struct AppLockRouteGate<Route: Equatable>: Equatable {
    private(set) var pending: Route?

    /// The route to open now, or nil when it was held for later.
    mutating func admit(_ route: Route, concealed: Bool) -> Route? {
        guard concealed else { pending = nil; return route }
        pending = route
        return nil
    }

    /// The held route once content is no longer concealed.
    mutating func release(concealed: Bool) -> Route? {
        guard !concealed, let route = pending else { return nil }
        pending = nil
        return route
    }

    mutating func discard() { pending = nil }
}

@MainActor
final class AppLockManager: ObservableObject {
    static let shared = AppLockManager()

    static let enabledKey = "coco.appLock.enabled"
    static let timeoutKey = "coco.appLock.timeout"

    @Published private(set) var machine: AppLockMachine
    @Published private(set) var availability: AppLockAvailability
    @Published private(set) var sceneActive: Bool
    @Published private(set) var busy = false

    private let authenticator: AppLockAuthenticating
    private let defaults: UserDefaults
    private let clock: () -> TimeInterval
    private var routes = AppLockRouteGate<String>()
    private var routeHandler: ((String) -> Void)?

    /// `CLOCK_MONOTONIC` on Darwin keeps counting while the device sleeps and
    /// ignores wall-clock changes.
    nonisolated static func monotonicNow() -> TimeInterval {
        TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000
    }

    init(authenticator: AppLockAuthenticating = SystemAppLockAuthenticator(),
         defaults: UserDefaults = .standard,
         clock: @escaping () -> TimeInterval = AppLockManager.monotonicNow,
         sceneActive: Bool = false) {
        self.authenticator = authenticator
        self.defaults = defaults
        self.clock = clock
        self.sceneActive = sceneActive
        var enabled = defaults.bool(forKey: Self.enabledKey)
        #if DEBUG
        // Debug-only: UI fixtures, harnesses and hosted unit tests never
        // inherit a developer's lock. Release builds have no bypass.
        if defaults === UserDefaults.standard,
           ProcessInfo.processInfo.arguments.contains("-uiHarness") ||
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            enabled = false
        }
        #endif
        let timeout = AppLockTimeout(rawValue: defaults.integer(forKey: Self.timeoutKey)) ?? .immediately
        machine = AppLockMachine(enabled: enabled, timeout: timeout)
        availability = authenticator.availability()
    }

    var concealsContent: Bool { machine.concealsContent }
    var showsCurtain: Bool { machine.showsCurtain(sceneActive: sceneActive) }

    // MARK: Scene lifecycle

    func sceneWillResignActive() {
        sceneActive = false
    }

    func sceneDidEnterBackground() {
        sceneActive = false
        machine.didEnterBackground(at: clock())
    }

    func sceneDidBecomeActive() {
        sceneActive = true
        machine.didBecomeActive(at: clock())
        refreshAvailability()
        if machine.shouldAutoPrompt(sceneActive: true) {
            // Re-checked when the task runs: an explicit unlock in between
            // consumes the single automatic prompt.
            Task { [weak self] in
                guard let self, self.machine.shouldAutoPrompt(sceneActive: self.sceneActive) else { return }
                await self.unlock()
            }
        }
    }

    func refreshAvailability() {
        availability = authenticator.availability()
    }

    // MARK: Actions

    func lockNow() {
        machine.lock()
    }

    /// Never loops: one evaluation per call, and callers only invoke it from
    /// an explicit tap or the single armed automatic prompt.
    func unlock() async {
        guard sceneActive else { return }
        refreshAvailability()
        if case .unavailable(let reason) = availability {
            guard machine.beginAuthentication() else { return }
            machine.finishAuthentication(.unavailable(reason))
            return
        }
        guard machine.beginAuthentication() else { return }
        busy = true
        let result = await authenticator.authenticate(reason: "Unlock Coco to see your conversations.")
        busy = false
        machine.finishAuthentication(result)
        if result == .success { deliverPendingRoute() }
    }

    /// Turning the lock on first proves the device can verify the owner.
    @discardableResult
    func enable(timeout: AppLockTimeout? = nil) async -> AppLockAuthResult {
        guard !busy else { return .cancelled }
        refreshAvailability()
        if case .unavailable(let reason) = availability { return .unavailable(reason) }
        busy = true
        let result = await authenticator.authenticate(reason: "Turn on the Coco app lock.")
        busy = false
        guard result == .success else { return result }
        if let timeout { machine.timeout = timeout }
        machine.enable()
        persist()
        return .success
    }

    /// Turning the lock off requires the same verification.
    @discardableResult
    func disable() async -> AppLockAuthResult {
        guard !busy, machine.enabled, !machine.concealsContent else { return .cancelled }
        busy = true
        let result = await authenticator.authenticate(reason: "Turn off the Coco app lock.")
        busy = false
        guard result == .success else { return result }
        machine.disable()
        persist()
        deliverPendingRoute()
        return .success
    }

    func setTimeout(_ timeout: AppLockTimeout) {
        guard !machine.concealsContent else { return }
        machine.timeout = timeout
        persist()
    }

    private func persist() {
        defaults.set(machine.enabled, forKey: Self.enabledKey)
        defaults.set(machine.timeout.rawValue, forKey: Self.timeoutKey)
    }

    // MARK: Notification routes

    /// Notification and deep-link handlers call this instead of navigating
    /// directly. The route is opened once Coco is unlocked.
    func open(route: String) {
        if let now = routes.admit(route, concealed: machine.concealsContent) { routeHandler?(now) }
    }

    func setRouteHandler(_ handler: ((String) -> Void)?) {
        routeHandler = handler
        deliverPendingRoute()
    }

    var pendingRoute: String? { routes.pending }

    private func deliverPendingRoute() {
        guard routeHandler != nil, let route = routes.release(concealed: machine.concealsContent) else { return }
        routeHandler?(route)
    }
}
