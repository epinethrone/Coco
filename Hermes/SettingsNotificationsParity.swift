import SwiftUI
import UIKit
import UserNotifications

/// Notifications settings: the existing local reply alerts, plus the
/// readiness, pairing and preferences for host-backed background
/// notifications for the signed-in installation and profile.
struct CocoNotificationsParitySettings: View {
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @ObservedObject private var service = NotificationService.shared
    @ObservedObject private var store = NotificationService.shared.store
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @AppStorage(CocoNotificationSettings.key) private var optedIn = false
    @State private var status: UNAuthorizationStatus = .notDetermined
    @State private var busy = false
    @State private var problem: String?
    @State private var unpairResult: String?
    @State private var confirmUnpair = false

    private var scope: NotificationScope? { NotificationScope(server: connection.server) }

    /// Category and lock-screen choices only matter once background
    /// notifications can actually arrive from this host.
    private var backgroundPossible: Bool {
        guard let scope else { return false }
        if store.pairing(for: scope) != nil { return true }
        if case .available = service.hostCapability { return true }
        return false
    }

    var body: some View {
        CocoSettingsPage(title: "Notifications", onBack: onBack) {
            localSection
            backgroundSection
            if let scope, backgroundPossible { preferenceSections(scope) }
        }
        .task { await refresh() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await refresh() } } }
        .onChange(of: connection.server) { _, _ in Task { await refresh() } }
        .confirmationDialog("Unpair this iPhone?", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) {
                guard let scope else { return }
                Task { unpairResult = await service.unpair(scope, connection: connection) }
            }
        } message: {
            Text("Background notifications from this Mac and profile stop. Your conversations and approvals are not changed.")
        }
    }

    // MARK: Local alerts

    @ViewBuilder private var localSection: some View {
        CocoSettingsGroup {
            CocoSettingsToggle(title: "Allow notifications", isOn: Binding(
                get: { optedIn && CocoNotificationSettings.allowed(status) },
                set: { value in Task { await change(value) } }
            ))
            .disabled(busy)
        }
        CocoSettingsNote("Get notified when your agent responds while Coco is still open in the background.")
        if status == .denied {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "gear", title: "Open iOS Settings",
                                subtitle: "Notifications for Coco are turned off in iOS Settings.") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        }
        if let problem { CocoSettingsNote(problem) }
    }

    // MARK: Background readiness

    @ViewBuilder private var backgroundSection: some View {
        let state = service.state(for: scope)
        CocoSettingsGroup(title: "When Coco is closed") {
            CocoSettingsRow(icon: state == .ready ? "bell.badge" : "bell.slash",
                            title: state == .ready ? "Ready" : "Not available",
                            subtitle: state == .missingSigningEntitlement
                                ? "This version of Coco can’t receive push notifications."
                                : NotificationReadiness.summary(state))
            CocoSettingsDivider(leading: 20)
            CocoSettingsRow(title: "Push support in Coco", trailing: signingLabel)
            CocoSettingsDivider(leading: 20)
            CocoSettingsRow(title: "Permission on this iPhone", trailing: permissionLabel)
            CocoSettingsDivider(leading: 20)
            CocoSettingsRow(title: "Push service on your Mac", trailing: hostLabel)
            CocoSettingsDivider(leading: 20)
            CocoSettingsRow(title: "This iPhone", trailing: store.pairing(for: scope) == nil ? "Not paired" : "Paired")
            if store.pairing(for: scope) != nil {
                CocoSettingsDivider(leading: 20)
                CocoSettingsRow(title: "Unpair this iPhone", destructive: true) { confirmUnpair = true }
                    .disabled(service.busy)
                    .accessibilityHint("Stops background notifications from this Mac and profile.")
            }
        }
        if let unpairResult { CocoSettingsNote(unpairResult) }
        if scope == nil {
            CocoSettingsNote("Sign in to Hermes to check background notifications.")
        }
        CocoSettingsNote("Notifications while Coco is closed need three things: a version of Coco with push support, permission on this iPhone, and a push service running on your own Mac. Hermes does not include that service yet, and Coco never uses a third-party relay.")
    }

    // MARK: Preferences

    @ViewBuilder private func preferenceSections(_ scope: NotificationScope) -> some View {
        let preferences = store.preferences(for: scope)
        CocoSettingsGroup(title: "Notify me about") {
            ForEach(Array(NotificationCategoryKind.allCases.enumerated()), id: \.element) { index, category in
                if index > 0 { CocoSettingsDivider(leading: 20) }
                CocoSettingsToggle(title: category.title, subtitle: category.detail, isOn: Binding(
                    get: { preferences.allows(category) },
                    set: { store.setCategory(category, enabled: $0, for: scope) }
                ))
            }
        }
        CocoSettingsGroup(title: "On the lock screen") {
            ForEach(Array(LockScreenPrivacyMode.allCases.enumerated()), id: \.element) { index, mode in
                if index > 0 { CocoSettingsDivider(leading: 20) }
                let selected = preferences.lockScreenPrivacy == mode
                Button { store.setPrivacy(mode, for: scope) } label: {
                    HStack {
                        Text(mode.label).font(.body).foregroundStyle(Color.primary)
                        Spacer(minLength: 8)
                        if selected {
                            Image(systemName: "checkmark").font(.body.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBlue)).accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12).frame(minHeight: 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        CocoSettingsNote("These choices apply to background notifications from this Mac and profile. Hidden shows only the kind of event. Approval requests never show their details on the lock screen and can only be approved inside Coco.")
    }

    // MARK: Labels

    private var signingLabel: String {
        switch service.entitlement {
        case .present: "Yes"
        case .absent: "No"
        case .unknown: "Not checked"
        }
    }

    private var permissionLabel: String {
        switch service.permission {
        case .authorized: "Allowed"
        case .provisional: "Delivered quietly"
        case .ephemeral: "Temporary"
        case .denied: "Denied"
        case .notDetermined: "Not requested"
        }
    }

    private var hostLabel: String {
        switch service.hostCapability {
        case .available: "Available"
        case .unavailable: "Not offered"
        case .unknown: "Not checked"
        }
    }

    // MARK: Actions

    private func refresh() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        await service.refreshPermission()
        service.setActiveScope(scope)
        await service.refreshHostCapability(connection: connection)
    }

    private func change(_ value: Bool) async {
        guard !busy else { return }
        busy = true; problem = nil
        defer { busy = false }
        if !value {
            await CocoNotificationSettings.disable()
            await refresh()
            return
        }
        do {
            let center = UNUserNotificationCenter.current()
            if status == .notDetermined {
                _ = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            }
            await refresh()
            optedIn = CocoNotificationSettings.allowed(status)
            if !optedIn { problem = "Allow notifications in iOS Settings to continue." }
        } catch { problem = "iOS could not complete the notification authorization request." }
    }
}
