import SwiftUI
import UIKit

// MARK: - Locked screen and app-switcher curtain

/// Opaque by design: no blur that could reveal content under Reduce
/// Transparency, and no animation, so the curtain is already in place when
/// iOS captures the app-switcher snapshot.
struct AppLockOverlayView: View {
    @ObservedObject var manager: AppLockManager
    @Environment(\.openURL) private var openURL
    @AccessibilityFocusState private var focusUnlock: Bool

    private var interactive: Bool { manager.concealsContent && manager.sceneActive }

    private var message: String {
        let name = manager.availability.biometry.name
        switch manager.machine.phase {
        case .lockedOut:
            return "Too many attempts. Wait a moment, then try again with your device passcode."
        case .unavailable(.noPasscode):
            return "Coco can only be unlocked when this iPhone has a passcode. Set one in iOS Settings, then try again. Coco stays locked until iOS can verify you."
        case .unavailable(.notAvailable):
            return "iOS cannot verify you right now. Try again in a moment. Coco stays locked until it can."
        case .authenticating:
            return "Waiting for \(name)…"
        default:
            switch manager.machine.notice {
            case .cancelled: return "Unlock was cancelled. Coco stays locked."
            case .failed: return "Coco could not verify you. Try again, or use your device passcode."
            default: return "Use \(name) or your device passcode to continue."
            }
        }
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 18) {
                    Image(systemName: manager.availability.biometry.symbol)
                        .font(.system(size: 44, weight: .regular))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(interactive ? "Coco is locked" : "Coco")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    if interactive {
                        Text(message)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        controls
                    }
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 48)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color.page.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("appLock.overlay")
        .onChange(of: interactive, initial: true) { _, value in
            if value { focusUnlock = true }
        }
    }

    @ViewBuilder private var controls: some View {
        let phase = manager.machine.phase
        VStack(spacing: 12) {
            Button {
                Task { await manager.unlock() }
            } label: {
                Text(phase == .lockedOut || phase == .unavailable(.notAvailable) || phase == .unavailable(.noPasscode)
                     ? "Try again" : manager.availability.biometry.unlockTitle)
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .disabled(manager.busy || phase == .authenticating)
            .accessibilityHint("Asks iOS to verify you with \(manager.availability.biometry.name) or your passcode.")
            .accessibilityFocused($focusUnlock)
            .accessibilityIdentifier("appLock.unlock")
            if phase == .unavailable(.noPasscode) {
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .frame(minHeight: 44)
            }
        }
        .padding(.top, 8)
    }
}

// MARK: - Window-level presentation

/// The curtain lives in its own window above every sheet and cover, which a
/// SwiftUI overlay on the root view cannot reach.
@MainActor
final class AppLockWindowPresenter {
    static let shared = AppLockWindowPresenter()
    private var window: UIWindow?
    private var observers: [NSObjectProtocol] = []
    private let accessibilityCurtain = AppLockAccessibilityCurtain()

    /// UIKit lifecycle notifications arrive synchronously, before the
    /// app-switcher snapshot, unlike a SwiftUI scene-phase change.
    func start(_ manager: AppLockManager) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let pairs: [(Notification.Name, @MainActor () -> Void)] = [
            (UIApplication.willResignActiveNotification, { manager.sceneWillResignActive() }),
            (UIApplication.didEnterBackgroundNotification, { manager.sceneDidEnterBackground() }),
            (UIApplication.didBecomeActiveNotification, { manager.sceneDidBecomeActive() }),
        ]
        for (name, action) in pairs {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    action()
                    self.update(manager)
                }
            })
        }
        if UIApplication.shared.applicationState == .active { manager.sceneDidBecomeActive() }
        update(manager)
    }

    func update(_ manager: AppLockManager) {
        if manager.showsCurtain { show(manager) } else { hide() }
    }

    private func show(_ manager: AppLockManager) {
        guard let scene = window?.windowScene ?? UIApplication.windowScene else { return }
        accessibilityCurtain.conceal(scene.windows.filter { $0.windowLevel == .normal })
        guard window == nil else { return }
        let main = scene.windows.first { $0.windowLevel == .normal }
        let cover = UIWindow(windowScene: scene)
        cover.windowLevel = .alert + 1
        cover.overrideUserInterfaceStyle = main?.overrideUserInterfaceStyle ?? .unspecified
        let host = UIHostingController(rootView: AppLockOverlayView(manager: manager))
        host.view.backgroundColor = .systemBackground
        host.view.accessibilityViewIsModal = true
        cover.rootViewController = host
        cover.makeKeyAndVisible()
        window = cover
        UIAccessibility.post(notification: .screenChanged, argument: host.view)
    }

    private func hide() {
        guard let cover = window else {
            accessibilityCurtain.restore()
            return
        }
        cover.isHidden = true
        window = nil
        accessibilityCurtain.restore()
        let scene = cover.windowScene
        scene?.windows.first { $0.windowLevel == .normal }?.makeKey()
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }
}

/// Suppress accessibility traversal of normal app windows while the lock
/// window is presented. Preserve preexisting hidden state on restoration.
@MainActor
final class AppLockAccessibilityCurtain {
    private var previous: [ObjectIdentifier: (window: UIWindow, hidden: Bool)] = [:]

    func conceal(_ windows: [UIWindow]) {
        for window in windows {
            let id = ObjectIdentifier(window)
            if previous[id] == nil {
                previous[id] = (window, window.accessibilityElementsHidden)
            }
            window.accessibilityElementsHidden = true
        }
    }

    func restore() {
        for entry in previous.values {
            entry.window.accessibilityElementsHidden = entry.hidden
        }
        previous.removeAll()
    }
}

/// Installed once at the window root. The opaque in-place cover also hides
/// the very first frame of a cold launch, before the window exists.
struct AppLockGate: ViewModifier {
    @ObservedObject private var manager = AppLockManager.shared

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(manager.showsCurtain)
            .allowsHitTesting(!manager.showsCurtain)
            .overlay {
                if manager.showsCurtain {
                    Color.page.ignoresSafeArea().accessibilityHidden(true)
                }
            }
            .onAppear { AppLockWindowPresenter.shared.start(manager) }
            .onChange(of: manager.showsCurtain) { _, _ in AppLockWindowPresenter.shared.update(manager) }
    }
}

extension View {
    func appLockProtected() -> some View { modifier(AppLockGate()) }
}

// MARK: - Settings

struct AppLockSettingsPage: View {
    let onBack: () -> Void
    @ObservedObject private var manager = AppLockManager.shared
    @Environment(\.openURL) private var openURL
    @State private var problem: String?

    private var biometry: AppLockBiometry { manager.availability.biometry }
    /// The wording iOS itself uses on the Home Screen menu.
    private var requireTitle: String { biometry == .passcodeOnly ? "Require Passcode" : "Require \(biometry.name)" }

    var body: some View {
        CocoSettingsPage(title: "App lock", onBack: onBack) {
            CocoSettingsGroup {
                CocoSettingsToggle(title: requireTitle,
                                   subtitle: biometry == .passcodeOnly ? nil : "Or your device passcode",
                                   isOn: Binding(get: { manager.machine.enabled }, set: { value in Task { await change(value) } }))
                    .disabled(manager.busy || (!manager.machine.enabled && !manager.availability.isAvailable))
                    .accessibilityIdentifier("appLock.toggle")
            }
            if case .unavailable(let reason) = manager.availability {
                CocoSettingsNote(reason == .noPasscode
                    ? "Set a passcode for this iPhone in iOS Settings to use the Coco app lock."
                    : "iOS cannot verify you right now, so the app lock cannot be turned on.")
                if reason == .noPasscode {
                    CocoSettingsGroup {
                        CocoSettingsRow(icon: "gear", title: "Open iOS Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                }
            }
            if let problem { CocoSettingsNote(problem) }
            CocoSettingsNote("Coco asks for \(biometry.name) or your passcode when it opens and when you come back after the time below. The app switcher shows a locked screen instead of your conversations.")
            if manager.machine.enabled {
                CocoSettingsGroup(title: "Require unlock") {
                    ForEach(AppLockTimeout.allCases) { option in
                        let selected = manager.machine.timeout == option
                        Button { manager.setTimeout(option) } label: {
                            HStack {
                                Text(option.label).font(.body).foregroundStyle(Color.primary)
                                Spacer()
                                if selected {
                                    Image(systemName: "checkmark").font(.body.weight(.semibold))
                                        .foregroundStyle(Color(uiColor: .systemBlue))
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 20).padding(.vertical, 12)
                            .frame(minHeight: 56).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        if option != AppLockTimeout.allCases.last { CocoSettingsDivider() }
                    }
                }
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "lock", title: "Lock now", action: { manager.lockNow() })
                }
            }
            CocoSettingsNote("The lock hides what Coco shows on screen. Your saved sign-in is protected by the iPhone Keychain either way. You can also lock Coco with iOS itself: touch and hold the Coco icon on the Home Screen and choose \(requireTitle). Coco cannot see whether that is on.")
        }
        .onAppear { manager.refreshAvailability() }
    }

    private func change(_ value: Bool) async {
        problem = nil
        let result = value ? await manager.enable() : await manager.disable()
        switch result {
        case .success: break
        case .cancelled: problem = value ? "The app lock was not turned on." : "The app lock is still on."
        case .failed, .lockedOut: problem = "iOS could not verify you. Nothing was changed."
        case .unavailable(.noPasscode): problem = "Set a device passcode first."
        case .unavailable(.notAvailable): problem = "iOS cannot verify you right now. Nothing was changed."
        }
    }
}
