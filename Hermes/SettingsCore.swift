import SwiftUI
import UniformTypeIdentifiers
import UIKit
import UserNotifications
import VisionKit
import AVFoundation

// MARK: - Settings

// Dark values measured from IMG_2659 and IMG_2651–2658.
// Light appearance is adaptive; no original light screenshot is available.
enum CocoSettingsStyle {
    static let page = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 26.0 / 255, alpha: 1) : .systemGroupedBackground
    })
    static let group = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 50.0 / 255, alpha: 1) : .secondarySystemGroupedBackground
    })
    static let catalog = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 41.0 / 255, alpha: 1) : .secondarySystemGroupedBackground
    })
    static let search = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 53.0 / 255, alpha: 1) : .secondarySystemGroupedBackground
    })
    static let secondary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 166.0 / 255, green: 168.0 / 255, blue: 172.0 / 255, alpha: 1) : .secondaryLabel
    })
    static let divider = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(red: 67.0 / 255, green: 67.0 / 255, blue: 68.0 / 255, alpha: 1) : .separator
    })
}

struct CocoSettingsGroup<Content: View>: View {
    var title: String? = nil
    var fill: Color = CocoSettingsStyle.group
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                Text(title)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(CocoSettingsStyle.secondary)
                    .padding(.horizontal, 12)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }
}

struct CocoSettingsDivider: View {
    var leading: CGFloat = 16
    var body: some View {
        Rectangle().fill(CocoSettingsStyle.divider)
            .frame(height: 1)
            .padding(.leading, leading).padding(.trailing, 16)
            .accessibilityHidden(true)
    }
}

struct CocoSettingsRow: View {
    var icon: String? = nil
    /// Bundled service artwork; drawn instead of the symbol when there is one.
    var artwork: String? = nil
    let title: String
    var subtitle: String? = nil
    var trailing: String? = nil
    var destructive = false
    /// Off for rows that choose or unfold in place instead of opening a page.
    var opens = true
    var action: (() -> Void)? = nil

    private var row: some View {
        HStack(spacing: 14) {
            if let artwork {
                BrandTile(asset: artwork, size: 28)
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: 21, weight: .regular))
                    .frame(width: 28)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(destructive ? Color.red : Color.primary)
                if let subtitle {
                    Text(subtitle).font(.footnote)
                        .foregroundStyle(CocoSettingsStyle.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing).foregroundStyle(CocoSettingsStyle.secondary)
            }
            if action != nil && !destructive && opens {
                Image(systemName: "chevron.right")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(CocoSettingsStyle.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    var body: some View {
        if let action {
            Button(action: action) { row }
                .buttonStyle(.plain)
        } else {
            row.accessibilityElement(children: .combine)
        }
    }
}

struct CocoSettingsHeader: View {
    let title: String
    let onBack: () -> Void
    var onAdd: (() -> Void)? = nil
    var addLabel = "Add"

    var body: some View {
        ZStack {
            Text(title).font(.headline)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 52)
                .accessibilityAddTraits(.isHeader)
            GlassCircleButton(icon: "chevron.left", label: "Back", action: onBack)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onAdd {
                GlassCircleButton(icon: "plus", label: addLabel, action: onAdd)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }
}

struct CocoSettingsPage<Content: View>: View {
    let title: String
    let onBack: () -> Void
    var onAdd: (() -> Void)? = nil
    var background: Color = CocoSettingsStyle.page
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            CocoSettingsHeader(title: title, onBack: onBack, onAdd: onAdd)

            ScrollView {
                VStack(alignment: .leading, spacing: 24) { content }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 28)
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
            }
            .softVerticalScrollEdge()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(background.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct CocoSettingsNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.footnote)
            .foregroundStyle(CocoSettingsStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
    }
}

// MARK: - Shared settings controls
//
// Every settings page builds its controls from these, so a choice, a switch, a
// text field and a primary action look and behave the same everywhere. A raw
// Picker, Toggle or TextField in a settings group is a miss.

/// A switch in a settings group.
struct CocoSettingsToggle: View {
    var icon: String? = nil
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(spacing: 14) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 21, weight: .regular))
                        .frame(width: 28)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body)
                    if let subtitle {
                        Text(subtitle).font(.footnote)
                            .foregroundStyle(CocoSettingsStyle.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(Color(uiColor: .systemBlue))
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
    }
}

/// One choice from a list: the title, the current value, and a menu.
struct CocoSettingsPicker<Value: Hashable>: View {
    var icon: String? = nil
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    @Environment(\.isEnabled) private var isEnabled

    private var current: String { options.first { $0.value == selection }?.label ?? "Choose" }

    var body: some View {
        Menu {
            Picker(title, selection: $selection) {
                ForEach(options, id: \.value) { option in Text(option.label).tag(option.value) }
            }
        } label: {
            HStack(spacing: 14) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 21, weight: .regular))
                        .frame(width: 28)
                        .accessibilityHidden(true)
                }
                Text(title).font(.body).foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(current).font(.body)
                    .foregroundStyle(CocoSettingsStyle.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(CocoSettingsStyle.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityLabel(title)
        .accessibilityValue(current)
    }
}

/// A text or secret field in a settings group.
struct CocoSettingsField: View {
    let placeholder: String
    @Binding var text: String
    var secure = false
    var keyboard: UIKeyboardType = .default
    /// Off for names a person reads; on for keys, addresses and identifiers.
    var literal = true

    var body: some View {
        Group {
            if secure { SecureField(placeholder, text: $text) } else { TextField(placeholder, text: $text) }
        }
        .font(.body)
        .keyboardType(keyboard)
        .textInputAutocapitalization(literal ? .never : .sentences)
        .autocorrectionDisabled(literal)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
    }
}

/// The page's primary action. Disabled and working states are always visible.
struct CocoSettingsButton: View {
    let title: String
    var busyTitle: String? = nil
    var busy = false
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy { ProgressView().tint(.white) }
                Text(busy ? busyTitle ?? title : title).font(.body.weight(.semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(AppearanceGradient.primary, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy || !enabled)
        .opacity(enabled || busy ? 1 : 0.45)
    }
}

/// The centered icon, name and one-line explanation that open a detail page.
struct CocoSettingsIntro: View {
    let icon: String
    var artwork: String? = nil
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: 12) {
            if let artwork {
                BrandTile(asset: artwork, size: 60)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 28, weight: .regular))
                    .frame(width: 60, height: 60)
                    .background(CocoSettingsStyle.group, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .accessibilityHidden(true)
            }
            Text(title).font(.title2.bold()).multilineTextAlignment(.center)
            Text(text).font(.subheadline)
                .foregroundStyle(CocoSettingsStyle.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
    }
}

enum CocoSettingsRoute: String, CaseIterable, Identifiable, Hashable {
    case connectors = "Connectors"
    case devices = "Devices"
    case permissions = "Permissions"
    case messaging = "Messaging channels"
    case notifications = "Notifications"
    case appearance = "Appearance"
    case appLock = "App lock"
    case agent = "Agent settings"
    case profiles = "Profiles"
    case providers = "Models & providers"
    case skills = "Skills"
    case tools = "Tools"
    case plugins = "Plugins"
    case data = "Data controls"
    case server = "Hermes server"
    case pending = "Pending messages"
    case support = "Help & about"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .connectors: "powerplug"
        case .devices: "iphone"
        case .permissions: "hand.raised"
        case .messaging: "bubble"
        case .notifications: "bell"
        case .appearance: "paintbrush"
        case .appLock: "faceid"
        case .agent: "slider.horizontal.3"
        case .profiles: "person.2"
        case .providers: "cpu"
        case .skills: "puzzlepiece.extension"
        case .tools: "wrench.and.screwdriver"
        case .plugins: "puzzlepiece"
        case .data: "lock.shield"
        case .server: "server.rack"
        case .pending: "tray"
        case .support: "questionmark.circle"
        }
    }

    // Unsupported commerce has no destination. Disconnected hosts keep their
    // supported routes, rather than looking like the account lost settings.
    static let rootGroups: [[Self]] = [
        [.connectors, .messaging, .devices],
        [.providers, .agent, .permissions],
        [.notifications, .appearance, .appLock],
        [.data, .pending, .server],
        [.support]
    ]

    static let agentChildren: [Self] = [.profiles, .skills, .tools, .plugins]
}

enum CocoSettingsReadStatus: Equatable {
    case disconnected, loading, ready, empty, unsupported, failed

    static func failure(httpStatus: Int) -> Self {
        [404, 405, 501].contains(httpStatus) ? .unsupported : .failed
    }

    var message: String {
        switch self {
        case .disconnected: "Connect to Hermes to see these settings."
        case .loading: "Loading…"
        case .ready: ""
        case .empty: "No settings returned."
        case .unsupported: "This setting is not available on the connected host."
        case .failed: "Could not load this setting."
        }
    }
}

/// Captures the configured account, installation, profile and auth generation.
/// Keep this in memory only; never log or persist the server record.
struct CocoSettingsScope: Equatable {
    let server: StoredHermesServer
    let profile: String
    let generation: UUID

    @MainActor init?(_ connection: HermesConnection) {
        guard connection.state == .connected, let server = connection.server else { return nil }
        self.server = server
        profile = connection.currentProfile
        generation = connection.authenticationGeneration
    }

    var query: [URLQueryItem] { [URLQueryItem(name: "profile", value: profile)] }

    @MainActor func isCurrent(_ connection: HermesConnection) -> Bool {
        !Task.isCancelled && CocoSettingsScope(connection) == self
    }
}

struct CocoSettingsStatusView: View {
    let status: CocoSettingsReadStatus
    var retry: (() -> Void)? = nil

    var body: some View {
        if status != .ready {
            VStack(alignment: .leading, spacing: 10) {
                if status == .loading {
                    ProgressView(status.message)
                } else {
                    Text(status.message).foregroundStyle(CocoSettingsStyle.secondary)
                }
                if status == .failed, let retry {
                    Button("Try again", action: retry)
                        .buttonStyle(.plain)
                        .foregroundStyle(Color(uiColor: .systemBlue))
                        .frame(minHeight: 44, alignment: .leading)
                }
            }
            .font(.footnote)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var connection: HermesConnection
    @State private var path: [CocoSettingsRoute] = []
    @State private var showUsage = false
    var onOpenPendingChat: () -> Void = {}
    var ideaStore: IdeaStore? = nil
    var onPaired: (CocoSettingsScope) -> Void = { _ in }


    var body: some View {
        NavigationStack(path: $path) {
            list
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: CocoSettingsRoute.self) { page in
                    destinationView(page)
                        .toolbar(.hidden, for: .navigationBar)
                }
                .sheet(isPresented: $showUsage) { UsageView() }
        }
        .presentationDetents([.large])
        .presentationCornerRadius(36)
        .presentationDragIndicator(.hidden)
        .presentationBackground(CocoSettingsStyle.page)
    }

    private func back() { if !path.isEmpty { path.removeLast() } }

    @ViewBuilder private func destinationView(_ page: CocoSettingsRoute) -> some View {
        switch page {
        case .connectors: ConnectorsView(onBack: back)
        case .devices: CocoDevicesSettings(onBack: back, onPaired: onPaired)
        case .permissions: PermissionSettingsView(onBack: back)
        case .messaging: CocoMessagingSettings(onBack: back)
        case .notifications: CocoNotificationsParitySettings(onBack: back)
        case .appearance: AppearanceView(onBack: back)
        case .appLock: CocoAppLockSettings(onBack: back)
        case .agent: CocoAgentSettings(onBack: back, onOpen: { path.append($0) })
        case .profiles: CocoProfilesSettings(onBack: back)
        case .providers: CocoModelsProvidersSettings(onBack: back)
        case .skills: SkillsView(onBack: back)
        case .tools: ToolsetsView(onBack: back)
        case .plugins: PluginsSettingsView(onBack: back)
        case .data: CocoDataSettings(onBack: back, onOpenChat: { dismiss(); onOpenPendingChat() },
                                     ideaStore: ideaStore)
        case .server: ServerView(onBack: back)
        case .pending: PendingMessagesView(onBack: back, onOpenChat: { dismiss(); onOpenPendingChat() })
        case .support:
            CocoSettingsPage(title: page.rawValue, onBack: back) {
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "book", title: "Hermes documentation", subtitle: "Opens in Safari") {
                        openURL(URL(string: "https://hermes-agent.nousresearch.com/docs")!)
                    }
                    CocoSettingsDivider(leading: 62)
                    CocoSettingsRow(icon: "doc.text", title: "Hermes source code and license", subtitle: "Opens in Safari") {
                        openURL(URL(string: "https://github.com/NousResearch/hermes-agent")!)
                    }
                }
            }
        }
    }

    private func settingsRows(_ rows: [CocoSettingsRoute]) -> some View {
        CocoSettingsGroup {
            ForEach(rows) { row in
                CocoSettingsRow(icon: row.icon, title: row.rawValue,
                                subtitle: row == .agent ? (connection.server == nil ? "No server configured" : connection.currentProfile) : nil,
                                action: { path.append(row) })
                if row != rows.last { CocoSettingsDivider(leading: 62) }
            }
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            GlassCircleButton(icon: "xmark", label: "Close") { dismiss() }
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 16)
                .padding(.vertical, 16)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Text("Settings").font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, -4)

                    // Hermes is self-hosted: do not show the reference design's subscription,
                    // reset date, quota or fabricated progress.
                    CocoSettingsGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Hermes usage").font(.body)
                                Spacer()
                                Text(connection.state == .connected ? "Connected" : "Not connected")
                                    .font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                            }
                            Text("Tokens and estimated cost for the last 30 days. Your model providers bill you directly.")
                                .font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                        }
                        .padding(20)
                        .accessibilityElement(children: .combine)
                        CocoSettingsDivider(leading: 20)
                        Button { showUsage = true } label: {
                            Text("View usage")
                                .font(.body)
                                .foregroundStyle(Color(uiColor: .systemBlue))
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .padding(.horizontal, 20).padding(.vertical, 8)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(connection.state != .connected)
                        .opacity(connection.state == .connected ? 1 : 0.45)
                    }

                    ForEach(Array(CocoSettingsRoute.rootGroups.enumerated()), id: \.offset) { _, rows in
                        if !rows.isEmpty { settingsRows(rows) }
                    }
                    Text(BuildInfo.summary)
                        .font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 28)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .softVerticalScrollEdge()
        }
        .background(CocoSettingsStyle.page.ignoresSafeArea())
    }
}


// MARK: - Reference Settings pages

struct CocoDevicesSettings: View {
    let onBack: () -> Void
    let onPaired: (CocoSettingsScope) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.scenePhase) private var phase
    @State private var showDevice = false
    @State private var showPairing = false
    @State private var pairing: (scope: CocoSettingsScope, expiresAt: Date)?

    private struct PairingRead: Equatable {
        let scope: CocoSettingsScope?
        let active: Bool
        let sheetOpen: Bool
    }

    private var pairingRead: PairingRead {
        PairingRead(scope: connection.openToken == nil ? CocoSettingsScope(connection) : nil,
                    active: phase == .active, sheetOpen: showPairing)
    }

    private var pairedProfile: String? {
        guard let pairing, pairing.scope == pairingRead.scope, pairing.expiresAt > Date() else { return nil }
        return pairing.scope.profile
    }

    var body: some View {
        let read = pairingRead
        let profile = pairedProfile
        CocoSettingsPage(title: "Devices", onBack: onBack) {
            CocoSettingsGroup(title: "This device") {
                Button { showDevice = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "iphone")
                            .font(.system(size: 22))
                            .frame(width: 42, height: 42)
                            .background(Color.surface, in: RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(UIDevice.current.model).font(.body)
                            HStack(spacing: 5) {
                                Circle().fill(Color.green).frame(width: 8, height: 8)
                                Text("Active · iOS").font(.footnote)
                                    .foregroundStyle(CocoSettingsStyle.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(CocoSettingsStyle.secondary)
                    }.padding(20).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            CocoSettingsNote("Coco shows only this iPhone. Hermes does not list other devices to apps.")
            CocoSettingsGroup(title: "Feed and Ideas") {
                CocoSettingsRow(icon: profile == nil ? "qrcode.viewfinder" : "checkmark.circle",
                                title: profile == nil ? "Pair this iPhone" : "iPhone paired",
                                subtitle: profile.map { "With \($0)" }
                                    ?? (connection.state == .connected ? "Scan the code shown on your Mac for \(connection.currentProfile)" : "Sign in to pair"),
                                action: { showPairing = true })
            }
            CocoSettingsNote("Pairing lets Feed and Ideas personalize from this iPhone. Scanning a new code replaces the current pairing only after the new one is verified.")
            .sheet(isPresented: $showPairing) {
                CocoPairingSheet(currentlyPaired: pairedProfile != nil, onPaired: onPaired).environmentObject(connection)
            }
            CocoHostStatusSection(page: .devices)
        }
        .task(id: read) { await refreshPairing(read) }
        .sheet(isPresented: $showDevice) {
            CocoSettingsPage(title: "This device", onBack: { showDevice = false }) {
                CocoSettingsGroup {
                    CocoSettingsRow(title: UIDevice.current.model, trailing: "iOS " + UIDevice.current.systemVersion)
                    CocoSettingsDivider()
                    CocoSettingsRow(title: "Hermes", trailing: connection.state == .connected ? "Connected" : "Not connected")
                    CocoSettingsDivider()
                    CocoSettingsRow(title: "Feed and Ideas", trailing: pairedProfile == nil ? "Not paired" : "Paired")
                }
            }
            .presentationBackground(CocoSettingsStyle.page)
        }
    }

    private func refreshPairing(_ read: PairingRead) async {
        guard read == pairingRead, !Task.isCancelled, read.active, let scope = read.scope else { return }
        let enrollments = PersonalizationKeychainEnrollments()
        guard let record = enrollments.record(for: scope), let verified = record.verified(for: scope, now: Date()),
              enrollments.signer(for: verified) != nil else {
            pairing = nil
            return
        }
        pairing = (scope, verified.expiresAt)
        try? await Task.sleep(for: .seconds(max(0, verified.expiresAt.timeIntervalSinceNow)))
        guard !Task.isCancelled, read == pairingRead else { return }
        pairing = nil
    }
}

private struct CocoPairingSheet: View {
    let currentlyPaired: Bool
    let onPaired: (CocoSettingsScope) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var showSignIn = false
    @State private var needsSignIn = false
    @State private var scanning = false
    @State private var requestingCamera = false
    @State private var scope: CocoSettingsScope?
    @State private var attempt = UUID()
    @State private var enrollment: Task<Void, Never>?
    @State private var message: String?
    @State private var pairedProfile: String?

    var body: some View {
        CocoSettingsPage(title: currentlyPaired || pairedProfile != nil ? "iPhone pairing" : "Pair this iPhone",
                         onBack: { dismiss() }) {
            if let pairedProfile {
                CocoSettingsNote("Paired with \(pairedProfile). Feed and Ideas still require an available personalization service.")
            } else if enrollment != nil {
                ProgressView("Pairing this iPhone…").padding(.horizontal, 12)
            } else if needsSignIn || CocoSettingsScope(connection) == nil {
                CocoSettingsNote("Sign in to your Hermes dashboard to pair this iPhone.")
                CocoSettingsGroup {
                    CocoSettingsRow(title: "Sign in", action: { showSignIn = true })
                }
            } else if connection.openToken != nil || connection.server?.baseURL.scheme != "https" {
                CocoSettingsNote("Pairing needs an HTTPS connection to a Hermes dashboard you sign in to.")
            } else if connection.server?.installID == nil {
                CocoSettingsNote("Hermes has not confirmed its identity yet. Reconnect, then try again.")
            } else {
                if currentlyPaired {
                    CocoSettingsNote("This iPhone is paired with \(connection.currentProfile). Scan again only to replace the saved pairing.")
                } else {
                    CocoSettingsNote("Scan the invitation shown on your own Mac for \(connection.currentProfile). Never scan an invitation sent by someone else.")
                }
                if requestingCamera {
                    ProgressView("Checking camera access…").padding(.horizontal, 12)
                } else if scanning {
                    CocoPairingScanner(receive: receive).frame(height: 280).id(attempt)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .accessibilityLabel("Camera viewfinder for the pairing code")
                } else {
                    CocoSettingsGroup {
                        CocoSettingsRow(icon: "qrcode.viewfinder", title: currentlyPaired ? "Scan new invitation" : "Scan invitation",
                                        action: startScan)
                    }
                }
            }
            if let message { CocoSettingsNote(message) }
        }
        .sheet(isPresented: $showSignIn) {
            ServerView(onPairingSignIn: {
                needsSignIn = false
                message = nil
                showSignIn = false
            }, onBack: { showSignIn = false })
        }
        .onChange(of: CocoSettingsScope(connection)) { _, current in
            if let scope, current != scope {
                reset()
                message = "The dashboard or profile changed. Scan a new invitation."
            }
        }
        .onChange(of: phase) { _, value in if value == .background { reset() } }
        .onDisappear { reset() }
    }

    private func reset() {
        attempt = UUID()
        requestingCamera = false
        scanning = false
        enrollment?.cancel()
        enrollment = nil
        scope = nil
        pairedProfile = nil
    }

    private func startScan() {
        guard let current = CocoSettingsScope(connection), current.server.installID != nil,
              current.server.baseURL.scheme == "https", connection.openToken == nil else { return }
        scope = current
        let token = attempt
        message = nil
        requestingCamera = true
        Task { @MainActor in
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard token == attempt, current.isCurrent(connection) else { return }
            requestingCamera = false
            guard allowed, DataScannerViewController.isSupported, DataScannerViewController.isAvailable else {
                message = "Camera scanning is unavailable. Check camera access in Settings."
                return
            }
            scanning = true
        }
    }

    private func receive(_ data: Data?) {
        guard scanning, phase == .active, let scope, scope.isCurrent(connection) else { return }
        scanning = false
        guard let data, let install = scope.server.installID else {
            message = "Couldn’t scan the invitation. Try again."
            return
        }
        let token = attempt
        enrollment = Task { @MainActor in
            defer { if token == attempt { enrollment = nil } }
            do {
                let context = PersonalizationPairingContext(serverInstallID: install,
                    serverAddress: scope.server.address, profile: scope.profile)
                guard let recordKey = PersonalizationKeychainEnrollments.recordKey(server: scope.server, profile: scope.profile) else {
                    throw PersonalizationPairingError.scopeMismatch
                }
                let vault = PersonalizationKeychainPairingVault()
                // A failed read must not be interpreted as no previous pin.
                let previous = try vault.read(recordKey).map {
                    try JSONDecoder().decode(PersonalizationEnrollmentRecord.self, from: Data($0.utf8))
                }
                let keys = previous.flatMap { PersonalizationWire.decodeBase64url($0.devicePublicKey, size: 32) }.map { [$0] } ?? []
                let pending = try PersonalizationPairingSession(scannedInvitation: data, context: context,
                    knownDeviceKeys: keys, now: Date(), uptime: PersonalizationLease.continuousNow(), mode: .dashboard)
                defer { pending.cancel() }
                if let previous, previous.installationPublicKey != pending.invitation.installationPublicKey {
                    message = "This server’s identity has changed. Pairing stopped."
                    return
                }
                guard token == attempt, scope.isCurrent(connection), phase == .active else { return }
                let (body, response) = try await connection.signedRequest(path: "api/coco/device-enroll",
                    method: "POST", json: ["version": 1, "invitation": String(decoding: data, as: UTF8.self),
                        "response": String(decoding: pending.response, as: UTF8.self)],
                    stored: scope.server, allowRelogin: false)
                guard token == attempt, scope.isCurrent(connection), phase == .active else { return }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    switch (response as? HTTPURLResponse)?.statusCode {
                    case 401: needsSignIn = true
                    case 403: message = "This invitation was refused. Check the selected profile and scan a new invitation."
                    case 429: message = "The server has reached its enrollment limit."
                    case 503: message = "Personalization is unavailable on this server."
                    default: message = "Couldn’t pair with this server. Scan a new invitation."
                    }
                    return
                }
                let completion = try pending.acceptReceipt(body, now: Date(), uptime: PersonalizationLease.continuousNow())
                guard completion.record.verified(for: scope, now: Date()) != nil else {
                    throw PersonalizationPairingError.scopeMismatch
                }
                // No suspension between the scope check, verification and the scoped Keychain commit.
                _ = try PersonalizationPairingStore.commit(completion, vault: vault)
                PersonalizationEnrollmentChanges.publish()
                onPaired(scope)
                pairedProfile = scope.profile
            } catch {
                guard token == attempt, scope.isCurrent(connection), phase == .active else { return }
                if case PersonalizationPairingError.storage(rolledBack: false) = error {
                    PersonalizationEnrollmentChanges.publish()
                    message = "Pairing failed and the previous keys could not be restored."
                } else {
                    message = "Couldn’t verify or save pairing. Scan a new invitation."
                }
            }
        }
    }
}

private struct CocoPairingScanner: UIViewControllerRepresentable {
    let receive: (Data?) -> Void
    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var callback: ((Data?) -> Void)?
        func finish(_ scanner: DataScannerViewController, _ data: Data?) {
            let callback = self.callback; self.callback = nil; scanner.stopScanning(); callback?(data)
        }
        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard items.count == 1, case .barcode(let code) = items[0], let text = code.payloadStringValue else { return }
            finish(scanner, Data(text.utf8))
        }
        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            finish(scanner, nil)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        let delegate = context.coordinator
        delegate.callback = receive; scanner.delegate = delegate
        Task { @MainActor in
            guard delegate.callback != nil else { return }
            do { try scanner.startScanning() } catch { delegate.finish(scanner, nil) }
        }
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        coordinator.callback = nil; scanner.stopScanning()
    }
}

/// The one place for model provider keys, opened from Models & providers.
private struct CocoProviderKeysPage: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        CocoSettingsPage(title: "API keys", onBack: { dismiss() }) {
            CocoProviderKeysSection()
        }
    }
}

/// Every messaging channel the host knows, its real state, and setup where
/// the host supports it. Opened from Settings and from Connectors.
struct CocoMessagingSettings: View {
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = MessagingChannelsModel()
    @State private var detail: ChannelSelection?
    @State private var installing: MessagingCatalogEntry?
    @State private var notice: String?

    private struct ChannelSelection: Identifiable {
        let id: String
        let scope: CocoSettingsScope
    }

    var body: some View {
        CocoSettingsPage(title: "Messaging channels", onBack: onBack) {
            CocoSettingsNote("Chat with Coco in other messaging apps.")
            if let scope = model.scope, scope == CocoSettingsScope(connection), model.status == .ready {
                content(scope)
            } else if model.status == .empty, model.scope == CocoSettingsScope(connection) {
                CocoSettingsNote("Hermes does not report any messaging channels for this profile.")
            } else {
                CocoSettingsStatusView(status: CocoSettingsScope(connection) == nil ? .disconnected
                                       : (model.scope == CocoSettingsScope(connection) ? model.status : .loading),
                                       retry: { Task { await model.load(connection: connection) } })
            }
            if let notice { CocoSettingsNote(notice) }
            CocoHostStatusSection(page: .messaging)
        }
        .refreshable { await model.load(connection: connection) }
        .task(id: CocoSettingsScope(connection)) { await model.load(connection: connection) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.load(connection: connection) } }
        }
        .sheet(item: $detail, onDismiss: { Task { await model.load(connection: connection) } }) { selection in
            MessagingChannelPage(channelID: selection.id, model: model, scope: selection.scope)
        }
        .confirmationDialog("Add this channel?", isPresented: Binding(
            get: { installing != nil }, set: { if !$0 { installing = nil } }), titleVisibility: .visible,
            presenting: installing) { entry in
            Button("Add \(entry.title)") {
                installing = nil
                guard let scope = model.scope else { return }
                Task { notice = await model.install(entry, connection: connection, scope: scope) }
            }
            Button("Cancel", role: .cancel) { installing = nil }
        } message: { entry in
            Text([entry.disclosure, "Hermes downloads and installs it on your Mac for \(model.scope?.profile ?? "this profile")."]
                .filter { !$0.isEmpty }.joined(separator: " "))
        }
    }

    @ViewBuilder private func content(_ scope: CocoSettingsScope) -> some View {
        let https = scope.server.baseURL.scheme?.lowercased() == "https"
        let setUp = model.channels.filter(\.isSetUp)
        let available = model.channels.filter { !$0.isSetUp && !$0.isForDevelopers }
        let technical = model.channels.filter { !$0.isSetUp && $0.isForDevelopers }
        if model.gatewayStopped {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "play.circle", title: model.busy ? "Starting…" : "Start messaging",
                                subtitle: "The messaging gateway on your Mac is not running",
                                action: https && !model.busy ? { Task { notice = await model.startGateway(connection: connection, scope: scope) } } : nil)
            }
        }
        if !setUp.isEmpty {
            CocoSettingsGroup(title: "Your channels") { rows(setUp, scope: scope, showState: true) }
        }
        if !available.isEmpty {
            CocoSettingsGroup(title: "Available") { rows(available, scope: scope, showState: false) }
        }
        if !technical.isEmpty {
            CocoSettingsGroup(title: "For developers") { rows(technical, scope: scope, showState: false) }
        }
        let addable = model.catalog.filter { $0.blockedReason.isEmpty }
        if !addable.isEmpty {
            CocoSettingsGroup(title: "More channels") {
                ForEach(addable) { entry in
                    CocoSettingsRow(icon: "plus.bubble", artwork: BrandIcon.asset(for: entry.name), title: entry.title,
                                    subtitle: entry.summary.isEmpty ? nil : entry.summary,
                                    action: https && !model.busy ? { installing = entry } : nil)
                    if entry.id != addable.last?.id { CocoSettingsDivider(leading: 60) }
                }
            }
        }
        if !https { CocoSettingsNote("Coco can show channel status over this connection. Setting channels up needs HTTPS.") }
        CocoSettingsGroup {
            CocoSettingsRow(icon: "arrow.clockwise", title: "Refresh", action: { Task { await model.load(connection: connection) } })
        }
    }

    private func rows(_ channels: [MessagingChannel], scope: CocoSettingsScope, showState: Bool) -> some View {
        ForEach(channels) { channel in
            CocoSettingsRow(icon: CocoMessagingIcon.symbol(for: channel.id), artwork: BrandIcon.asset(for: channel.id), title: channel.name,
                            subtitle: showState ? channel.errorMessage.map(channel.humanize)
                                : (channel.summary.isEmpty ? nil : channel.summary),
                            trailing: showState ? channel.stateLabel : nil,
                            action: { detail = ChannelSelection(id: channel.id, scope: scope) })
            if channel.id != channels.last?.id { CocoSettingsDivider(leading: 60) }
        }
    }
}

struct CocoDataSettings: View {
    let onBack: () -> Void
    var onOpenChat: () -> Void = {}
    var ideaStore: IdeaStore? = nil
    @EnvironmentObject private var connection: HermesConnection
    @State private var showArchived = false
    @State private var showIdeas = false

    var body: some View {
        Group {
            if showIdeas, let ideaStore {
                IdeaPersonalizationSettings(store: ideaStore, scope: CocoSettingsScope(connection), onBack: { showIdeas = false })
            } else {
                DataControlsPage(onBack: onBack, onShowArchived: { showArchived = true },
                                 onOpenIdeas: ideaStore != nil ? { showIdeas = true } : nil)
            }
        }
        .sheet(isPresented: $showArchived) {
            CocoArchivedSettings(onBack: { showArchived = false },
                                 onOpenChat: { showArchived = false; onOpenChat() })
        }

    }
}

/// Archived chats: paged, searchable, restorable and deletable.
private struct CocoArchivedSettings: View {
    let onBack: () -> Void
    var onOpenChat: () -> Void = {}
    var body: some View {
        ArchivedSessionsView(onBack: onBack, onOpenChat: onOpenChat)
    }
}

// MARK: - Native notifications

@MainActor
enum CocoNotificationSettings {
    static let key = "coco.notifications.enabled"
    static let prefix = "coco.reply."
    static func allowed(_ status: UNAuthorizationStatus) -> Bool {
        status == .authorized || status == .provisional || status == .ephemeral
    }

    /// The caller must provide a genuine, observed completion ID.
    /// No message contents, names or host identifiers appear on the lock screen.
    static func completedReply(_ id: UUID) {
        guard UserDefaults.standard.bool(forKey: key),
              UIApplication.shared.applicationState == .background else { return }
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard allowed(settings.authorizationStatus),
                  UserDefaults.standard.bool(forKey: key),
                  UIApplication.shared.applicationState == .background else { return }
            let content = UNMutableNotificationContent()
            content.title = "Coco"
            content.body = "Your agent has responded."
            content.sound = .default
            try? await center.add(UNNotificationRequest(identifier: prefix + id.uuidString,
                                                        content: content, trigger: nil))
        }
    }

    static func disable() async {
        UserDefaults.standard.set(false, forKey: key)
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { $0.hasPrefix(prefix) })
        let delivered = await center.deliveredNotifications()
        center.removeDeliveredNotifications(withIdentifiers: delivered.map(\.request.identifier).filter { $0.hasPrefix(prefix) })
    }
}

// MARK: - App lock

struct CocoAppLockSettings: View {
    let onBack: () -> Void
    var body: some View { AppLockSettingsPage(onBack: onBack) }
}


// MARK: - Pending messages

private struct PendingRecoveryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct PendingMessagesView: View {
    @EnvironmentObject private var chat: HermesChat
    @EnvironmentObject private var connection: HermesConnection
    let onBack: () -> Void
    let onOpenChat: () -> Void
    @State private var entries: [OutgoingRecoverySummary] = []
    @State private var problem: String?
    @State private var removal: OutgoingRecoverySummary?
    @State private var exportRequest: OutgoingRecoverySummary?
    @State private var document: PendingRecoveryDocument?
    @State private var exportName = "coco-pending-message.json"
    @State private var exporting = false

    var body: some View {
        CocoSettingsPage(title: "Pending messages", onBack: onBack) {
            CocoSettingsNote("Messages saved on this iPhone that have not been confirmed by Hermes. A waiting message is sent only in its original chat. An unconfirmed one may already have run.")
            if let problem {
                CocoSettingsNote(problem)
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "arrow.clockwise", title: "Refresh", action: reload)
                }
            } else if entries.isEmpty {
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "tray", title: "No pending messages", subtitle: "Everything you sent has been confirmed.")
                }
            }
            ForEach(entries) { entry in
                CocoSettingsGroup(title: entry.isActive ? "Sending…" : entry.delivery.label) {
                    CocoSettingsRow(title: entry.preview.isEmpty ? "Message with attachments" : entry.preview,
                                    subtitle: details(entry))
                    ForEach(Array(entry.attachmentNames.enumerated()), id: \.offset) { _, name in
                        CocoSettingsDivider(leading: 60)
                        CocoSettingsRow(icon: "paperclip", title: name)
                    }
                    CocoSettingsDivider()
                    if chat.canOpenOutgoing(entry) {
                        CocoSettingsRow(icon: "bubble.left", title: "Open original chat") {
                            if chat.openOutgoing(entry) { onOpenChat() } else { reload() }
                        }
                    } else {
                        CocoSettingsRow(icon: "bubble.left", title: "Original chat not available here",
                                        subtitle: "Switch to the original profile, or export the message to keep it.")
                    }
                    CocoSettingsDivider()
                    CocoSettingsRow(icon: "square.and.arrow.up", title: "Export recovery file") { exportRequest = entry }
                    CocoSettingsDivider()
                    CocoSettingsRow(icon: "trash", title: "Remove from iPhone", destructive: true,
                                    action: entry.isActive ? nil : { removal = entry })
                }
            }
        }
        .task { reload() }
        .onChange(of: chat.outboxRevision) { _, _ in reload() }
        .onChange(of: connection.server) { _, _ in
            entries = []; removal = nil; exportRequest = nil
            document = nil; exporting = false
            reload()
        }
        .confirmationDialog("Remove pending message?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible) {
            Button("Remove from iPhone", role: .destructive) {
                guard let entry = removal else { return }
                removal = nil
                do { try chat.discardRecoveredOutgoing(entry); reload() }
                catch { report(error) }
            }
            Button("Cancel", role: .cancel) { removal = nil }
        } message: {
            Text("This deletes the local recovery copy, including its attachment bytes. It does not undo actions Hermes may already have accepted. Export first if you need a copy.")
        }
        .confirmationDialog("Export private message?", isPresented: Binding(
            get: { exportRequest != nil }, set: { if !$0 { exportRequest = nil } }
        ), titleVisibility: .visible) {
            Button("Choose file destination") {
                guard let entry = exportRequest else { return }
                exportRequest = nil
                do {
                    document = PendingRecoveryDocument(data: try chat.exportOutgoing(entry))
                    exportName = "coco-pending-" + entry.id.uuidString + ".json"
                    exporting = true
                } catch { report(error) }
            }
            Button("Cancel", role: .cancel) { exportRequest = nil }
        } message: {
            Text("The JSON recovery file includes the exact prompt, original conversation metadata and attachment bytes. Choose a private location. Exporting does not send anything to Hermes.")
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: exportName) { result in
            document = nil
            if case .failure(let error) = result { report(error) }
        }
    }

    private func details(_ entry: OutgoingRecoverySummary) -> String {
        var parts = ["Profile " + entry.target.profile]
        if let date = entry.sentAt { parts.append(date.formatted(date: .abbreviated, time: .shortened)) }
        if entry.target.installID == nil { parts.append("Original Mac not verified") }
        return parts.joined(separator: " · ")
    }

    private func reload() {
        do { entries = try chat.pendingOutgoing(); problem = nil }
        catch { entries = []; problem = "The saved queue could not be read. No messages have been discarded or sent." }
    }

    private func report(_ error: Error) {
        reload()
        problem = (error as? HermesFailure)?.message ?? "The operation could not be completed. The queue has been refreshed."
    }
}

// MARK: - Appearance

/// A live preview, then theme, avatar size and colour mode. Every
/// control writes the stored settings RootView reads, so the chat
/// behind the sheet changes as you pick.
struct AppearanceView: View {
    let onBack: () -> Void
    @AppStorage(StorageKey.chatTheme) private var theme: ChatTheme = .sand
    @AppStorage(StorageKey.avatarSize) private var size: AvatarSize = .large
    @AppStorage(StorageKey.appMode) private var mode: AppMode = .system

    var body: some View {
        CocoSettingsPage(title: "Appearance", onBack: onBack) {
            preview
            section("Chat theme") { themePicker }
            section("Avatar appearance") { sizePicker }
            section("Mode") { modePicker }
        }
    }

    /// A small phone standing in for the chat, running off the bottom
    /// of its area: the avatar at its chosen size over skeleton bubbles.
    private var preview: some View {
        VStack(spacing: 10) {
            VStack(spacing: 0) {
                if size != .hidden {
                    AvatarDisc(diameter: size.disc * 0.72)
                }
                Text("Hermes")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .glass(in: Capsule())
                    .offset(y: size == .hidden ? 0 : -8)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 20))

            ForEach(Array([118, 142, 100, 124, 110].enumerated()), id: \.offset) { index, width in
                let user = index.isMultiple(of: 2)
                RoundedRectangle(cornerRadius: 14)
                    .fill(user ? theme.color : Color.surface)
                    .frame(width: CGFloat(width), height: 30)
                    .frame(maxWidth: .infinity, alignment: user ? .trailing : .leading)
            }
        }
        .padding(12)
        .frame(width: 228)
        .background(Color.page, in: RoundedRectangle(cornerRadius: 46))
        .overlay(RoundedRectangle(cornerRadius: 46).strokeBorder(theme.color, lineWidth: 2))
        .frame(maxWidth: .infinity)
        .frame(height: 240, alignment: .top)
        .clipped()
        .accessibilityHidden(true)
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline).foregroundStyle(.secondary)
                .padding(.leading, 6)
            content()
        }
    }

    private var themePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(ChatTheme.allCases) { option in
                    Button { theme = option } label: {
                        Circle().fill(option.color)
                            .frame(width: 40, height: 40)
                            .padding(4)
                            .overlay {
                                if option == theme {
                                    Circle().strokeBorder(option.color, lineWidth: 2)
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(option.rawValue.capitalized)
                    .accessibilitySelected(option == theme)
                }
            }
            .padding(12)
        }
        .card()
    }

    private var sizePicker: some View {
        Menu {
            Picker("Size", selection: $size) {
                ForEach(AvatarSize.allCases) { Text($0.label).tag($0) }
            }
        } label: {
            HStack {
                Text("Size").foregroundStyle(.primary)
                Spacer()
                Text(size.label).foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18).padding(.vertical, 16)
            .contentShape(Rectangle())
        }
        .tint(.primary)
        .card()
    }

    private var modePicker: some View {
        VStack(spacing: 0) {
            ForEach(AppMode.allCases) { option in
                Button { mode = option } label: {
                    HStack {
                        Text(option.label).foregroundStyle(.primary)
                        Spacer()
                        if option == mode {
                            Image(systemName: "checkmark").font(.body.weight(.semibold))
                        }
                    }
                    .padding(.horizontal, 18).padding(.vertical, 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilitySelected(option == mode)
                if option != AppMode.allCases.last {
                    Divider().padding(.leading, 18)
                }
            }
        }
        .card()
    }
}

// MARK: - Agent settings

struct CocoAgentSettings: View {
    let onBack: () -> Void
    let onOpen: (CocoSettingsRoute) -> Void
    @EnvironmentObject private var connection: HermesConnection

    var body: some View {
        CocoSettingsPage(title: "Agent settings", onBack: onBack) {
            CocoSettingsGroup(title: "Current profile") {
                CocoSettingsRow(icon: "person.crop.circle", title: connection.server == nil ? "No profile configured" : connection.currentProfile,
                                action: { onOpen(.profiles) })
            }
            CocoSettingsNote("Settings apply to the selected profile, not to every agent on the host.")
            CocoSettingsGroup(title: "Configuration") {
                ForEach(CocoSettingsRoute.agentChildren.filter { $0 != .profiles }) { route in
                    CocoSettingsRow(icon: route.icon, title: route.rawValue, action: { onOpen(route) })
                    if route != CocoSettingsRoute.agentChildren.last { CocoSettingsDivider(leading: 62) }
                }
            }
        }
    }
}

struct CocoModelsProvidersSettings: View {
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @State private var status: CocoSettingsReadStatus = .disconnected
    @State private var model: String?
    @State private var provider: String?
    @State private var loadedScope: CocoSettingsScope?
    @State private var page: Page?
    @State private var reloadID = UUID()

    private struct ReadKey: Equatable {
        let scope: CocoSettingsScope?
        let reload: UUID
    }

    /// One item drives every sub-page, captured with the scope it opened for.
    private struct Page: Identifiable {
        enum Kind { case modelPicker, keys, signIns, customProviders, taskModels, preferences, mixture }
        let id = UUID()
        let kind: Kind
        let scope: CocoSettingsScope
    }

    var body: some View {
        let current = CocoSettingsScope(connection)
        let shown = loadedScope != nil && loadedScope == current
        CocoSettingsPage(title: "Models & providers", onBack: onBack) {
            CocoSettingsGroup(title: "Model") {
                CocoSettingsRow(icon: "cpu", artwork: shown ? BrandIcon.provider(provider) : nil, title: "Default model",
                                subtitle: shown ? model.map { [$0, provider].compactMap { $0 }.joined(separator: " · ") } ?? "Not chosen yet" : nil,
                                action: open(.modelPicker, current))
            }
            if current != nil, status == .empty {
                CocoSettingsNote("No default model is set for this profile. Choose one to start new conversations.")
            } else {
                CocoSettingsStatusView(status: current == nil ? .disconnected : status, retry: { reloadID = UUID() })
            }
            CocoSettingsNote(connection.server == nil ? "New conversations use the default model." : "New conversations in the \(connection.currentProfile) profile use this model. Conversations already open keep theirs.")
            CocoSettingsGroup(title: "Providers") {
                CocoSettingsRow(icon: "key", title: "API keys", subtitle: "Keys for model providers",
                                action: open(.keys, current))
                CocoSettingsDivider(leading: 62)
                CocoSettingsRow(icon: "person.badge.key", title: "Provider sign-ins", subtitle: "Accounts signed in through a browser",
                                action: open(.signIns, current))
                CocoSettingsDivider(leading: 62)
                CocoSettingsRow(icon: "server.rack", title: "Custom providers", subtitle: "Your own model servers",
                                action: open(.customProviders, current))
            }
            CocoSettingsGroup(title: "Advanced") {
                CocoSettingsRow(icon: "square.grid.2x2", title: "Task models", subtitle: "Models for titles, images, summaries and more",
                                action: open(.taskModels, current))
                CocoSettingsDivider(leading: 62)
                CocoSettingsRow(icon: "slider.horizontal.3", title: "Model preferences", subtitle: "Context window, reasoning and reply length",
                                action: open(.preferences, current))
                CocoSettingsDivider(leading: 62)
                CocoSettingsRow(icon: "square.stack.3d.up", title: "Mixture of Agents", subtitle: "Several models working on one reply",
                                action: open(.mixture, current))
            }
            if current == nil { CocoSettingsNote("Connect to Hermes to change models and providers.") }
        }
        .sheet(item: $page, onDismiss: { reloadID = UUID() }) { request in
            switch request.kind {
            case .modelPicker: ModelPickerView { _, _ in }
            case .keys: CocoProviderKeysPage()
            case .signIns: CocoProviderSignInsPage()
            case .customProviders: CocoCustomProvidersPage()
            case .taskModels: CocoTaskModelsPage()
            case .preferences: CocoAdvancedModelEditor(scope: request.scope)
            case .mixture: CocoMoaSettingsPage(scope: request.scope)
            }
        }
        .task(id: ReadKey(scope: current, reload: reloadID)) { await loadModel() }
        .onChange(of: current) { _, _ in page = nil }
    }

    private func open(_ kind: Page.Kind, _ scope: CocoSettingsScope?) -> (() -> Void)? {
        guard let scope else { return nil }
        return { if scope.isCurrent(connection) { page = Page(kind: kind, scope: scope) } }
    }

    private func loadModel() async {
        model = nil; provider = nil; loadedScope = nil
        guard let scope = CocoSettingsScope(connection) else { status = .disconnected; return }
        status = .loading
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/model/info", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                status = .failed; return
            }
            let name = (object["model"] as? String) ?? (object["model_name"] as? String) ?? (object["name"] as? String)
            model = name.flatMap { $0.isEmpty ? nil : $0 }
            provider = (object["provider"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            loadedScope = scope
            status = model == nil ? .empty : .ready
        } catch {
            if scope.isCurrent(connection) { status = .failed }
        }
    }
}

/// A small working indicator under a page's controls.
private struct CocoSettingsWorking: View {
    let text: String
    init(_ text: String = "Checking Hermes…") { self.text = text }
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text(text).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
        }
        .padding(.horizontal, 12)
        .accessibilityElement(children: .combine)
    }
}

/// Plain names for reasoning levels the host accepts.
enum CocoReasoningLabel {
    static func text(_ value: String) -> String {
        switch value {
        case "automatic": "Model default"
        case "inherit": "Same as main model"
        case "keep": "Keep current"
        case "none": "Off"
        case "xhigh": "Extra high"
        case "max": "Maximum"
        default: value.prefix(1).uppercased() + value.dropFirst()
        }
    }
}

// MARK: - Hermes server

/// The one server this app talks to: its dashboard address
/// and sign-in, following the same page skeleton as
/// Appearance. The password lives only in the Keychain
/// record the connection keeps; this page is a form over it.
struct ServerView: View {
    let onBack: () -> Void
    let onPairingSignIn: (() -> Void)?

    init(onPairingSignIn: (() -> Void)? = nil, onBack: @escaping () -> Void) {
        self.onBack = onBack
        self.onPairingSignIn = onPairingSignIn
    }

    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var formError: String?
    @State private var loaded = false
    @State private var confirmRestart = false
    @State private var confirmRemoveServer = false
    @State private var restartNote: String?
    @State private var restarting = false
    @State private var showProfiles = false
    @State private var showInstallations = false

    private var insecure: Bool {
        address.lowercased().hasPrefix("http://") || connection.server?.baseURL.scheme == "http"
    }

    var body: some View {
        CocoSettingsPage(title: onPairingSignIn == nil ? "Hermes server" : "Sign in to Hermes", onBack: onBack) {
            statusCard
            formCard
            if insecure {
                CocoSettingsNote("This address is not encrypted. Use it only on a trusted home network or through an encrypted tunnel; HTTPS is safer.")
            }
            if let formError { CocoSettingsNote(formError) }
            if onPairingSignIn == nil {
                actions
                if connection.state == .connected { profilesCard }
                installationsCard
                if connection.server != nil { removeCard }
            } else {
                CocoSettingsButton(title: "Sign in", busyTitle: "Signing in…", busy: connection.state == .connecting,
                                   enabled: !address.isEmpty && !username.isEmpty && !password.isEmpty) { connect() }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .sheet(isPresented: $showProfiles) { CocoProfilesSettings(onBack: { showProfiles = false }) }
        .sheet(isPresented: $showInstallations) { SettingsInstallationsView(onBack: { showInstallations = false }) }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let server = connection.server {
                address = server.address
                username = server.username
                password = server.password
            }
        }
        .confirmationDialog("Restart Hermes on the Mac?", isPresented: $confirmRestart, titleVisibility: .visible) {
            Button("Restart", role: .destructive) { restart() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Anything Hermes is in the middle of will be interrupted. It comes back on its own in a few seconds.")
        }
        .confirmationDialog("Remove Hermes server?", isPresented: $confirmRemoveServer, titleVisibility: .visible) {
            Button("Remove server and local data", role: .destructive) {
                if connection.removeServer() { address = ""; username = ""; password = "" }
                else { formError = "Could not remove the saved sign-in. Hermes has been disconnected; unlock the iPhone and try again." }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes saved credentials, this server's cached conversations and pending messages from this iPhone. It does not undo actions already accepted by Hermes.")
        }
    }

    private var profilesCard: some View {
        CocoSettingsGroup {
            CocoSettingsRow(icon: "person.2", title: "Profiles", trailing: connection.currentProfile,
                            action: { showProfiles = true })
        }
    }

    /// Saved installations, the host's fleet and connection diagnostics.
    private var installationsCard: some View {
        CocoSettingsGroup {
            CocoSettingsRow(icon: "square.stack.3d.up", title: "Installations & diagnostics",
                            trailing: connection.installations.installations.count > 1
                                ? "\(connection.installations.installations.count)" : nil,
                            action: { showInstallations = true })
        }
    }

    private var statusCard: some View {
        CocoSettingsGroup {
            HStack(spacing: 14) {
                Circle()
                    .fill(connection.state == .connected ? Color.green
                          : connection.state == .connecting ? Color.orange : CocoSettingsStyle.secondary)
                    .frame(width: 10, height: 10)
                    .frame(width: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(statusTitle).font(.body)
                    if let detail = statusDetail {
                        Text(detail).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                    }
                    if case .failed(let message) = connection.state {
                        Text(message).font(.footnote).foregroundStyle(.red)
                    }
                    if connection.state == .connected, !chat.attached {
                        Text(chat.attachFailure ?? "Connecting to chat…")
                            .font(.footnote)
                            .foregroundStyle(chat.attachFailure == nil ? CocoSettingsStyle.secondary : Color.orange)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(minHeight: 56)
            .accessibilityElement(children: .combine)
        }
    }

    private var statusTitle: String {
        switch connection.state {
        case .notConfigured: return "No server yet"
        case .disconnected: return connection.manuallyDisconnected ? "Disconnected" : "Not connected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .failed: return "Could not connect"
        }
    }

    private var statusDetail: String? {
        guard let server = connection.server else {
            return "Add your Hermes dashboard's address to connect."
        }
        switch connection.state {
        case .connected:
            return [server.hostLabel, server.version.map { "Hermes \($0)" }]
                .compactMap { $0 }.joined(separator: " · ")
        case .notConfigured:
            return nil
        case .disconnected where connection.manuallyDisconnected:
            return server.hostLabel + " · Connect to use Hermes again"
        default:
            return server.hostLabel
        }
    }

    private var formCard: some View {
        CocoSettingsGroup {
            CocoSettingsLabeledField(title: "Address", placeholder: "your-mac.ts.net", text: $address, keyboard: .URL)
            CocoSettingsDivider()
            CocoSettingsLabeledField(title: "Username", placeholder: "Dashboard username", text: $username)
            CocoSettingsDivider()
            CocoSettingsLabeledField(title: "Password", placeholder: "Dashboard password", text: $password, secure: true)
        }
    }

    private func restart() {
        restartNote = nil
        restarting = true
        Task {
            defer { restarting = false }
            do {
                try await connection.restartGateway()
                restartNote = "Restarting. Hermes reconnects on its own in a few seconds."
            } catch {
                restartNote = "Hermes did not restart. \((error as? HermesFailure)?.message ?? "Try again in a moment.")"
            }
        }
    }

    /// The form's values differ from the saved sign-in.
    private var edited: Bool {
        guard let server = connection.server else { return true }
        return address != server.address || username != server.username || password != server.password
    }

    @ViewBuilder private var actions: some View {
        if connection.state == .connected && !edited {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "arrow.clockwise.circle", title: restarting ? "Restarting…" : "Restart Hermes",
                                subtitle: "Restarts the gateway on your Mac",
                                action: restarting ? nil : { confirmRestart = true })
                CocoSettingsDivider(leading: 60)
                CocoSettingsRow(icon: "pause.circle", title: "Disconnect",
                                subtitle: "Stops using Hermes on this iPhone until you connect again",
                                action: { connection.disconnect() })
            }
            if let restartNote { CocoSettingsNote(restartNote) }
        } else {
            CocoSettingsButton(title: connection.state == .connected ? "Save and reconnect" : "Connect",
                               busyTitle: "Connecting…", busy: connection.state == .connecting,
                               enabled: !address.isEmpty) { connect() }
        }
    }

    private var removeCard: some View {
        CocoSettingsGroup {
            CocoSettingsRow(icon: "trash", title: "Remove server", destructive: true, action: { confirmRemoveServer = true })
        }
    }

    private func connect() {
        formError = nil
        if onPairingSignIn != nil && (try? HermesAddress.parse(address))?.scheme != "https" {
            formError = "Pairing needs an address that starts with https://."
            return
        }
        _ = chat.saveVisibleConversation()
        do {
            try connection.save(address: address, username: username, password: password)
        } catch let failure as HermesFailure {
            formError = failure.message
            return
        } catch {
            formError = "Use an address that starts with https://, or http:// only for a trusted home network."
            return
        }
        Task { @MainActor in
            await connection.connect()
            if connection.state == .connected, connection.openToken == nil { onPairingSignIn?() }
            else if connection.state == .connected, onPairingSignIn != nil {
                formError = "This dashboard does not require sign-in and cannot pair this iPhone."
            }
        }
    }
}


// MARK: - Scoped profile and provider settings

enum CocoProfileInventory {
    static func newName(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard name != "default", name.range(of: "^[a-z][a-z0-9_-]{0,31}$", options: .regularExpression) != nil else { return nil }
        return name
    }

    static func creationBody(name: String, cloneFrom: String? = nil) -> [String: Any] {
        var body: [String: Any] = ["name": name, "clone_from_default": false, "clone_all": false,
         "clone_channels": false, "mirror_credentials": false, "share_auth": false]
        // The host's configuration clone already copies .env and identity
        // files. These opt-outs prevent additional mirroring, not that copy.
        if let cloneFrom { body["clone_from"] = cloneFrom }
        return body
    }

    static func cloneSource(_ source: String?, in names: [String]) -> Bool {
        guard let source else { return true }
        return names.contains(source) && (source == "default" || newName(source) == source)
    }

    static func defaultDisplayName(from object: Any) -> String? {
        let rows: [[String: Any]]?
        if let list = object as? [[String: Any]] { rows = list }
        else { rows = (object as? [String: Any])?["profiles"] as? [[String: Any]] }
        guard let row = rows?.first(where: { ($0["name"] as? String) == "default" }),
              let name = row["display_name"] as? String else { return nil }
        return name
    }

    static func validDisplayName(_ input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= 64,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return name
    }

    static func names(from object: Any) -> [String]? {
        let raw: [String]
        if let rows = object as? [[String: Any]] {
            raw = rows.compactMap { ($0["name"] as? String) ?? ($0["id"] as? String) }
            guard raw.count == rows.count else { return nil }
        } else if let wrapper = object as? [String: Any] {
            if let rows = wrapper["profiles"] as? [[String: Any]] {
                return names(from: rows)
            }
            guard let list = wrapper["profiles"] as? [String] else { return nil }
            raw = list
        } else { return nil }
        guard raw.allSatisfy({ !$0.isEmpty && $0.count <= 100 && !$0.contains(where: \.isNewline) }) else { return nil }
        return Array(Set(raw)).sorted()
    }
}

struct CocoProfilesSettings: View {
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat
    @State private var names: [String] = []
    @State private var loadedScope: CocoSettingsScope?
    @State private var status: CocoSettingsReadStatus = .disconnected
    @State private var reload = UUID()
    @State private var problem: String?
    @State private var creationScope: CocoSettingsScope?
    @State private var showCreate = false
    @State private var creationNotice: String?
    @State private var defaultDisplayName: String?
    @State private var renameRequest: DisplayRename?
    @State private var lifecycleRequest: LifecycleRequest?

    private struct LifecycleRequest: Identifiable {
        let scope: CocoSettingsScope
        let name: String
        var id: String { name }
    }

    private struct DisplayRename: Identifiable {
        let scope: CocoSettingsScope
        let currentName: String
        var id: String { "default" }
    }

    private struct ReadKey: Equatable {
        let scope: CocoSettingsScope?
        let reload: UUID
    }

    var body: some View {
        CocoSettingsPage(title: "Profiles", onBack: onBack,
                         onAdd: loadedScope != nil && loadedScope == CocoSettingsScope(connection) ? {
                             creationScope = loadedScope; showCreate = true
                         } : nil) {
            if let scope = loadedScope, scope == CocoSettingsScope(connection), !names.isEmpty {
                CocoSettingsGroup(title: "Hermes profiles") {
                    ForEach(names, id: \.self) { name in
                        CocoSettingsRow(icon: "person.crop.circle",
                                        title: name == "default" && !(defaultDisplayName ?? "").isEmpty ? (defaultDisplayName ?? name) : name,
                                        subtitle: name == "default" && !(defaultDisplayName ?? "").isEmpty ? "default" : nil,
                                        trailing: name == scope.profile ? "In use" : nil,
                                        action: name == scope.profile ? nil : { select(name, scope: scope) })
                        if name != names.last { CocoSettingsDivider(leading: 62) }
                    }
                }
            }
            if let scope = loadedScope, scope == CocoSettingsScope(connection) {
                let named = names.filter { CocoProfileInventory.newName($0) == $0 }
                if defaultDisplayName != nil || !named.isEmpty {
                    CocoSettingsGroup(title: "Manage profiles") {
                        if let defaultDisplayName {
                            CocoSettingsRow(icon: "pencil", title: "Default profile name",
                                            subtitle: defaultDisplayName.isEmpty ? "default" : defaultDisplayName,
                                            action: { renameRequest = DisplayRename(scope: scope, currentName: defaultDisplayName) })
                        }
                        ForEach(named, id: \.self) { name in
                            if defaultDisplayName != nil || name != named.first { CocoSettingsDivider(leading: 62) }
                            CocoSettingsRow(icon: "person.crop.circle.badge.gearshape", title: name,
                                            subtitle: name == scope.profile ? "In use. Switch to another profile to change it." : "Rename or delete",
                                            action: name != scope.profile ? {
                                                lifecycleRequest = LifecycleRequest(scope: scope, name: name)
                                            } : nil)
                        }
                    }
                    CocoSettingsNote("The default profile can be renamed for display but not deleted. Other profiles can be renamed or deleted when they are not in use.")
                }
            }
            CocoSettingsStatusView(status: CocoSettingsScope(connection) == nil ? .disconnected : status,
                                   retry: { reload = UUID() })
            if let problem { CocoSettingsNote(problem) }
            if let creationNotice { CocoSettingsNote(creationNotice) }
            CocoSettingsNote("Switching profiles changes Coco's chats, settings and tools. Hermes on your computer keeps its own default profile.")
        }
        .task(id: ReadKey(scope: CocoSettingsScope(connection), reload: reload)) { await load() }
        .sheet(isPresented: $showCreate, onDismiss: { reload = UUID(); creationScope = nil }) {
            if let creationScope {
                CocoCreateProfilePage(scope: creationScope, existing: names) { creationNotice = $0 }
            }
        }
        .sheet(item: $renameRequest, onDismiss: { reload = UUID() }) { request in
            CocoRenameDefaultProfilePage(scope: request.scope, original: request.currentName) { creationNotice = $0 }
        }
        .sheet(item: $lifecycleRequest, onDismiss: { reload = UUID() }) { request in
            CocoProfileLifecyclePage(scope: request.scope, name: request.name) { creationNotice = $0 }
        }
        .onChange(of: CocoSettingsScope(connection)) { _, _ in
            creationNotice = nil
        }
    }

    private func load() async {
        names = []; loadedScope = nil; problem = nil; defaultDisplayName = nil
        guard let scope = CocoSettingsScope(connection) else { status = .disconnected; return }
        status = .loading
        do {
            let (data, response) = try await connection.signedRequest(path: "api/profiles", stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            let object = try JSONSerialization.jsonObject(with: data)
            guard let list = CocoProfileInventory.names(from: object) else {
                status = .failed; return
            }
            defaultDisplayName = CocoProfileInventory.defaultDisplayName(from: object)
            names = list; loadedScope = scope
            status = list.isEmpty ? .empty : .ready
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }

    private func select(_ name: String, scope: CocoSettingsScope) {
        guard scope.isCurrent(connection), loadedScope == scope, names.contains(name), name != scope.profile else { return }
        _ = chat.saveVisibleConversation()
        if connection.setProfile(name) { chat.switchProfile() }
        else { problem = "Could not save the selected profile on this iPhone." }
    }
}

struct CocoProviderKey: Identifiable, Equatable {
    let id: String
    let provider: String
    let isSet: Bool
    /// The host's own identifier, used for the logo and to group keys.
    var slug = ""

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.provider == b.provider && a.isSet == b.isSet }

    var artwork: String? { BrandIcon.provider(slug, provider) }

    /// Several providers accept their key under more than one name. Offer each
    /// provider once, and not at all when it already has a key.
    static func offered(_ keys: [Self]) -> [Self] {
        let saved = Set(keys.filter(\.isSet).map(\.slug))
        var best: [String: Self] = [:]
        for key in keys where !key.isSet && !saved.contains(key.slug) {
            guard let other = best[key.slug] else { best[key.slug] = key; continue }
            if !other.id.hasSuffix("_API_KEY"), key.id.hasSuffix("_API_KEY") { best[key.slug] = key }
        }
        return keys.filter { best[$0.slug]?.id == $0.id }
    }

    static func inventory(from object: Any) -> [Self]? {
        guard let map = object as? [String: Any] else { return nil }
        // Only host-advertised provider secrets. Channel, custom environment,
        // and non-secret configuration fields have their own owners.
        return map.compactMap { key, value -> Self? in
            guard key.range(of: "^[A-Z_][A-Z0-9_]{0,127}$", options: .regularExpression) != nil,
                  let row = value as? [String: Any],
                  row["is_password"] as? Bool == true,
                  row["channel_managed"] as? Bool != true,
                  row["custom"] as? Bool != true,
                  let provider = row["provider"] as? String, !provider.isEmpty,
                  let isSet = row["is_set"] as? Bool else { return nil }
            let label = (row["provider_label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? provider
            return Self(id: key, provider: String(label.prefix(150)), isSet: isSet, slug: provider)
        }.sorted {
            if $0.provider != $1.provider { return $0.provider.localizedCaseInsensitiveCompare($1.provider) == .orderedAscending }
            return $0.id < $1.id
        }
    }

    static func validSecret(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 16_384 &&
        value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !value.contains(where: \.isNewline) &&
        !value.contains("\0") && !value.contains("••••") && !value.contains("****")
    }
}

private struct CocoProviderKeysSection: View {
    @EnvironmentObject private var connection: HermesConnection
    @State private var rows: [CocoProviderKey] = []
    @State private var scope: CocoSettingsScope?
    @State private var status: CocoSettingsReadStatus = .disconnected
    @State private var editor: Editor?
    @State private var reload = UUID()
    @State private var notice: String?

    private struct Editor: Identifiable {
        let key: CocoProviderKey
        let scope: CocoSettingsScope
        var id: String { key.id }
    }

    private struct ReadKey: Equatable {
        let scope: CocoSettingsScope?
        let reload: UUID
    }

    var body: some View {
        let current = CocoSettingsScope(connection)
        VStack(alignment: .leading, spacing: 24) {
            CocoSettingsNote("Hermes keeps these keys on your computer for the \(connection.currentProfile) profile. A saved key is never shown again.")
            if let scope, scope == current {
                let configured = rows.filter(\.isSet)
                let available = CocoProviderKey.offered(rows)
                if !configured.isEmpty {
                    keyGroup("Saved API keys", keys: configured, scope: scope)
                }
                if !available.isEmpty {
                    keyGroup("Add a key", keys: available, scope: scope)
                }
            }
            CocoSettingsStatusView(status: current == nil ? .disconnected : status, retry: { reload = UUID() })
            if let notice { CocoSettingsNote(notice) }
            if current?.server.baseURL.scheme?.lowercased() != "https", current != nil {
                CocoSettingsNote("Use an HTTPS connection to add, replace or remove provider secrets.")
            }
        }
        .sheet(item: $editor, onDismiss: { reload = UUID() }) { request in
            CocoProviderKeyEditor(key: request.key, scope: request.scope) { notice = $0 }
        }
        .task(id: ReadKey(scope: current, reload: reload)) { await load() }
        .onChange(of: current) { _, _ in
            editor = nil; notice = nil
        }
    }

    private func keyGroup(_ title: String, keys: [CocoProviderKey], scope: CocoSettingsScope) -> some View {
        CocoSettingsGroup(title: title) {
            ForEach(keys) { key in
                CocoSettingsRow(icon: "key", artwork: key.artwork, title: key.provider,
                                subtitle: keys.filter { $0.slug == key.slug }.count > 1 ? key.id : nil,
                                action: scope.server.baseURL.scheme?.lowercased() == "https" ? {
                                    guard scope.isCurrent(connection) else { return }
                                    editor = Editor(key: key, scope: scope)
                                } : nil)
                if key != keys.last { CocoSettingsDivider(leading: 62) }
            }
        }
    }

    private func load() async {
        rows = []; scope = nil
        guard let captured = CocoSettingsScope(connection) else { status = .disconnected; return }
        status = .loading
        do {
            let (data, response) = try await connection.signedRequest(path: "api/env", query: captured.query,
                                                                      stored: captured.server)
            guard captured.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            guard let keys = CocoProviderKey.inventory(from: try JSONSerialization.jsonObject(with: data)) else {
                status = .failed; return
            }
            rows = keys; scope = captured
            status = keys.isEmpty ? .empty : .ready
        } catch { if captured.isCurrent(connection) { status = .failed } }
    }
}

private struct CocoProviderKeyEditor: View {
    let key: CocoProviderKey
    let scope: CocoSettingsScope
    let onResult: (String) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var secret = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmRemove = false

    private var current: Bool { scope == CocoSettingsScope(connection) && scope.server.baseURL.scheme?.lowercased() == "https" }

    var body: some View {
        CocoSettingsPage(title: key.provider, onBack: { if !busy { secret = ""; dismiss() } }) {
            CocoSettingsIntro(icon: "key", artwork: key.artwork, title: key.provider,
                              text: key.isSet ? "An API key is saved for this provider." : "Add an API key so Hermes can use this provider.")
            CocoSettingsGroup(title: key.isSet ? "Replace key" : "API key") {
                CocoSettingsField(placeholder: key.isSet ? "New API key" : "Paste API key", text: $secret, secure: true)
                    .disabled(busy || !current)
            }
            CocoSettingsNote("Stored by Hermes in the \(scope.profile) profile as \(key.id). The saved key is never shown. Keys are sent only over HTTPS.")
            CocoSettingsButton(title: key.isSet ? "Replace key" : "Save key", busyTitle: "Saving…", busy: busy,
                               enabled: current && CocoProviderKey.validSecret(secret)) {
                let value = secret; secret = ""
                Task { await change(value: value) }
            }
            if key.isSet {
                CocoSettingsGroup {
                    CocoSettingsRow(title: "Remove key", destructive: true,
                                    action: current && !busy ? { confirmRemove = true } : nil)
                }
            }
            if let problem { CocoSettingsNote(problem) }
            if !current { CocoSettingsNote("The connection or profile changed. Close this page before editing another key.") }
        }
        .interactiveDismissDisabled(busy)
        .onChange(of: current) { _, valid in if !valid { secret = ""; confirmRemove = false } }
        .onDisappear { secret = "" }
        .confirmationDialog("Remove this API key?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove key", role: .destructive) { Task { await change(value: nil) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes will stop using this key in \(scope.profile). Models or tools that rely on it may stop working. Provider sign-ins are not affected.")
        }
    }

    private func change(value: String?) async {
        guard current, scope.isCurrent(connection), !busy,
              value.map(CocoProviderKey.validSecret) ?? key.isSet else { return }
        busy = true; problem = nil
        defer { busy = false }
        do {
            // Re-read before writing to avoid using a stale catalog entry.
            let (before, beforeResponse) = try await connection.signedRequest(path: "api/env", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (beforeResponse as? HTTPURLResponse)?.statusCode == 200,
                  let live = CocoProviderKey.inventory(from: try JSONSerialization.jsonObject(with: before)),
                  live.contains(key) else {
                problem = "The key's status changed. Reopen this page before editing."; return
            }
            var body: [String: Any] = ["key": key.id, "profile": scope.profile]
            if let value { body["value"] = value }
            let (data, response) = try await connection.signedRequest(
                path: "api/env", method: value == nil ? "DELETE" : "PUT", json: body,
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, receipt["key"] as? String == key.id else {
                problem = "The host did not confirm the change. Close and reopen to check its status."; return
            }
            let (after, afterResponse) = try await connection.signedRequest(path: "api/env", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (afterResponse as? HTTPURLResponse)?.statusCode == 200,
                  let live = CocoProviderKey.inventory(from: try JSONSerialization.jsonObject(with: after)),
                  live.first(where: { $0.id == key.id })?.isSet == (value != nil) else {
                problem = "Hermes accepted the request, but the resulting key status could not be verified."; return
            }
            onResult(value == nil ? "\(key.provider) key removed." : "\(key.provider) key saved. Hermes has not yet tested it with the provider.")
            dismiss()
        } catch {
            if scope.isCurrent(connection) { problem = "The result is unconfirmed. Reopen the key list before retrying." }
        }
    }
}


private struct CocoCreateProfilePage: View {
    let scope: CocoSettingsScope
    let existing: [String]
    let onResult: (String) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var busy = false
    @State private var problem: String?
    @State private var attempted = false
    @State private var cloneFrom: String?
    @State private var confirmClone = false

    private var validName: String? {
        guard let candidate = CocoProfileInventory.newName(name),
              !existing.contains(where: { $0.lowercased() == candidate }) else { return nil }
        return candidate
    }

    var body: some View {
        CocoSettingsPage(title: "New profile", onBack: { if !busy { dismiss() } }) {
            CocoSettingsGroup(title: "Name") {
                CocoSettingsField(placeholder: "e.g. personal", text: $name)
                    .disabled(busy || attempted)
            }
            CocoSettingsNote("Lowercase, starting with a letter. Letters, numbers, hyphens and underscores are allowed.")
            CocoSettingsGroup(title: "Start from") {
                CocoSettingsPicker(icon: "doc.on.doc", title: "Copy settings from", selection: $cloneFrom,
                                   options: [(value: nil as String?, label: "Nothing, start fresh")] +
                                   existing.filter { CocoProfileInventory.cloneSource($0, in: existing) }
                                       .map { (value: Optional($0), label: $0) })
                    .disabled(busy || attempted)
            }
            if cloneFrom != nil {
                CocoSettingsNote("Copies settings, skills, plugins, identity and memory. Settings can include API keys and private data. Messaging channels and conversation history are not copied.")
            } else {
                CocoSettingsNote("Starts empty, without conversations, messaging channels or API keys.")
            }
            CocoSettingsNote("A profile is not a separate security account: Hermes may fall back to the default profile's sign-ins. Coco stays on the current profile until you switch.")
            CocoSettingsButton(title: cloneFrom == nil ? "Create profile" : "Copy profile", busyTitle: "Creating…", busy: busy,
                               enabled: validName != nil && !attempted && scope == CocoSettingsScope(connection)) {
                guard let candidate = validName else { return }
                if cloneFrom == nil { Task { await create(candidate, source: nil) } }
                else { confirmClone = true }
            }
            if let problem { CocoSettingsNote(problem) }
            if scope != CocoSettingsScope(connection) { CocoSettingsNote("The connection changed. Close this page and reopen Profiles.") }
        }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Copy this profile?", isPresented: $confirmClone, titleVisibility: .visible) {
            Button("Copy profile") {
                guard let candidate = validName, let source = cloneFrom else { return }
                Task { await create(candidate, source: source) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Settings, memory, skills and possibly API keys will be copied from \(cloneFrom ?? "the source profile"). Conversation history and messaging channels are not copied.")
        }
    }

    private func create(_ candidate: String, source: String?) async {
        guard scope.isCurrent(connection), !busy, !attempted, validName == candidate,
              cloneFrom == source, CocoProfileInventory.cloneSource(source, in: existing) else { return }
        busy = true; attempted = true; problem = nil
        defer { busy = false }
        do {
            let (before, beforeResponse) = try await connection.signedRequest(path: "api/profiles", stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (beforeResponse as? HTTPURLResponse)?.statusCode == 200,
                  let list = CocoProfileInventory.names(from: try JSONSerialization.jsonObject(with: before)),
                  !list.contains(where: { $0.lowercased() == candidate }),
                  CocoProfileInventory.cloneSource(source, in: list) else {
                problem = "The profile list changed. Close and reopen Profiles."; return
            }
            let (data, response) = try await connection.signedRequest(
                path: "api/profiles", method: "POST", json: CocoProfileInventory.creationBody(name: candidate, cloneFrom: source),
                stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true,
                  receipt["name"] as? String == candidate else {
                problem = "Creation was not confirmed. Close and check the profile list before trying again."; return
            }
            let (after, afterResponse) = try await connection.signedRequest(path: "api/profiles", stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (afterResponse as? HTTPURLResponse)?.statusCode == 200,
                  let list = CocoProfileInventory.names(from: try JSONSerialization.jsonObject(with: after)),
                  list.contains(candidate) else {
                problem = "Hermes accepted creation, but the new profile could not be verified."; return
            }
            let warnings = receipt["warnings"] as? [Any] ?? []
            let result = source == nil ? "Profile \(candidate) created" : "Profile \(candidate) copied"
            onResult(warnings.isEmpty ? result + ". Tap it to switch to it." :
                result + ", but Hermes reported setup warnings. Check its settings on Hermes before using it.")
            dismiss()
        } catch { if scope.isCurrent(connection) { problem = "The outcome is unconfirmed. Check Profiles before trying again." } }
    }
}

private struct CocoRenameDefaultProfilePage: View {
    let scope: CocoSettingsScope
    let original: String
    let onResult: (String) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var busy = false
    @State private var attempted = false
    @State private var problem: String?

    var body: some View {
        CocoSettingsPage(title: "Default profile name", onBack: { if !busy { dismiss() } }) {
            CocoSettingsGroup(title: "Name") {
                CocoSettingsField(placeholder: "Display name", text: $name, literal: false)
                    .disabled(busy || attempted)
            }
            CocoSettingsNote("Only the name you see changes. Hermes still calls this profile default.")
            CocoSettingsButton(title: "Save", busyTitle: "Saving…", busy: busy,
                               enabled: !attempted && scope == CocoSettingsScope(connection) &&
                                   CocoProfileInventory.validDisplayName(name).map { $0 != original } == true) {
                guard let value = CocoProfileInventory.validDisplayName(name) else { return }
                Task { await save(value) }
            }
            if let problem { CocoSettingsNote(problem) }
            if scope != CocoSettingsScope(connection) { CocoSettingsNote("The connection changed. Close this page before editing another profile.") }
        }
        .onAppear { if !attempted { name = original } }
        .interactiveDismissDisabled(busy)
    }

    private func save(_ value: String) async {
        guard scope.isCurrent(connection), !busy, !attempted,
              CocoProfileInventory.validDisplayName(value) == value, value != original else { return }
        busy = true; attempted = true; problem = nil
        defer { busy = false }
        do {
            let (before, beforeResponse) = try await connection.signedRequest(path: "api/profiles", stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (beforeResponse as? HTTPURLResponse)?.statusCode == 200,
                  CocoProfileInventory.defaultDisplayName(from: try JSONSerialization.jsonObject(with: before)) == original else {
                problem = "The display name changed or is no longer available. Reopen Profiles."; return
            }
            let (data, response) = try await connection.signedRequest(path: "api/profiles/default", method: "PATCH",
                json: ["new_name": value], stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, receipt["name"] as? String == "default",
                  receipt["display_name"] as? String == value else {
                problem = "The change was not confirmed. Reopen Profiles to check the display name."; return
            }
            let (after, afterResponse) = try await connection.signedRequest(path: "api/profiles", stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (afterResponse as? HTTPURLResponse)?.statusCode == 200,
                  CocoProfileInventory.defaultDisplayName(from: try JSONSerialization.jsonObject(with: after)) == value else {
                problem = "The host accepted the change, but its saved display name could not be verified."; return
            }
            onResult("Default profile name updated.")
            dismiss()
        } catch { if scope.isCurrent(connection) { problem = "The result is unconfirmed. Reopen Profiles before retrying." } }
    }
}

// MARK: - Provider account authorization

struct CocoOAuthAccount: Identifiable, Equatable {
    let id: String
    let name: String
    let flow: String
    let loggedIn: Bool?
    let inherited: Bool
    let environmentKey: Bool
    let disconnectable: Bool
    let splitSignOut: Bool
    var cliLogin = false
    var cliAccounts = false
    var cliMissing = false
    var cliVerified: Bool? = nil

    var canStart: Bool {
        loggedIn == false && !inherited && !environmentKey &&
        (flow == "device_code" || flow == "pkce")
    }
    var canDisconnect: Bool {
        loggedIn == true && !inherited && !environmentKey && disconnectable &&
        (flow == "device_code" || (flow == "pkce" && splitSignOut))
    }
    var state: String {
        if inherited { return "From default profile" }
        if environmentKey && loggedIn == true { return "Using API key" }
        if flow == "external" && cliLogin {
            if cliMissing { return "Not installed" }
            if let cliVerified { return cliVerified ? "Signed in" : "Not signed in" }
            return "Set up on Hermes"
        }
        if let loggedIn { return loggedIn ? "Signed in" : "Not signed in" }
        return "Status unknown"
    }

    static func safeIdentifier(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$", options: .regularExpression) != nil
    }

    static func inventory(from object: Any) -> [Self]? {
        guard let object = object as? [String: Any],
              let providers = object["providers"] as? [[String: Any]] else { return nil }
        var seen = Set<String>()
        return providers.compactMap { row in
            guard let id = row["id"] as? String, safeIdentifier(id), seen.insert(id).inserted,
                  let name = row["name"] as? String, !name.isEmpty else { return nil }
            let state = row["status"] as? [String: Any]
            return Self(id: id, name: String(name.prefix(150)),
                        flow: row["flow"] as? String ?? "",
                        loggedIn: state?["logged_in"] as? Bool,
                        inherited: state?["inherited"] as? Bool == true || state?["inherited_from_default"] as? Bool == true,
                        environmentKey: state?["source"] as? String == "env_var",
                        disconnectable: row["disconnectable"] as? Bool == true,
                        splitSignOut: row["split_sign_out"] as? Bool == true,
                        cliLogin: row["flow"] as? String == "external" && row["cli_login"] is [String: Any],
                        cliAccounts: (row["cli_login"] as? [String: Any])?["accounts"] as? Bool == true,
                        cliMissing: (row["cli_missing"] as? String).map { !$0.isEmpty } ?? false,
                        cliVerified: state?["auth_verified"] as? Bool)
        }
    }
}

struct CocoOAuthSession: Equatable {
    let id: String
    let flow: String
    let url: URL?
    let userCode: String?
    let expiresAt: Date
    let pollInterval: Int

    static func authorizationURL(_ value: String?) -> URL? {
        guard let value, value.count <= 16_384,
              let parts = URLComponents(string: value),
              parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              let url = parts.url else { return nil }
        return url
    }

    static func parse(_ object: [String: Any], expectedFlow: String, now: Date = Date()) -> Self? {
        guard let id = object["session_id"] as? String, CocoOAuthAccount.safeIdentifier(id),
              let flow = object["flow"] as? String, flow == expectedFlow,
              flow == "pkce" || flow == "device_code",
              let seconds = object["expires_in"] as? Int, (1...86_400).contains(seconds),
              let interval = object["poll_interval"] as? Int, (1...3600).contains(interval) else { return nil }
        let url = authorizationURL(object[flow == "pkce" ? "auth_url" : "verification_url"] as? String)
        let code = (object["user_code"] as? String).flatMap {
            !$0.isEmpty && $0.count <= 128 && !$0.contains(where: \.isNewline) ? $0 : nil
        }
        // Keep a valid session identifier even if the authorization link is
        // unusable: the user can still explicitly cancel the host's session.
        return Self(id: id, flow: flow, url: url, userCode: flow == "device_code" ? code : nil,
                    expiresAt: now.addingTimeInterval(TimeInterval(seconds)), pollInterval: max(2, interval))
    }
    var canAuthorize: Bool { url != nil && (flow == "pkce" || userCode != nil) }
}

/// Provider sign-ins as their own page.
private struct CocoProviderSignInsPage: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        CocoSettingsPage(title: "Provider sign-ins", onBack: { dismiss() }) {
            CocoOAuthStatusSection()
        }
    }
}

private struct CocoOAuthStatusSection: View {
    @EnvironmentObject private var connection: HermesConnection
    @State private var rows: [CocoOAuthAccount] = []
    @State private var scope: CocoSettingsScope?
    @State private var status: CocoSettingsReadStatus = .disconnected
    @State private var reload = UUID()
    @State private var selection: Selection?

    private struct Selection: Identifiable {
        let account: CocoOAuthAccount
        let scope: CocoSettingsScope
        var id: String { account.id }
    }
    private struct ReadKey: Equatable {
        let scope: CocoSettingsScope?
        let reload: UUID
    }

    var body: some View {
        let current = CocoSettingsScope(connection)
        VStack(alignment: .leading, spacing: 24) {
            if let scope, scope == current, !rows.isEmpty {
                CocoSettingsGroup {
                    ForEach(rows) { row in
                        CocoSettingsRow(icon: "person.badge.key", artwork: BrandIcon.provider(row.id, row.name), title: row.name, trailing: row.state,
                                        action: { selection = Selection(account: row, scope: scope) })
                        if row.id != rows.last?.id { CocoSettingsDivider(leading: 62) }
                    }
                }
                CocoSettingsNote("Sign-ins belong to the \(scope.profile) profile. A sign-in from the default profile is managed there.")
            }
            if current != nil, status == .empty {
                CocoSettingsNote("Hermes has no providers that sign in through a browser.")
            } else {
                CocoSettingsStatusView(status: current == nil ? .disconnected : status, retry: { reload = UUID() })
            }
        }
        .sheet(item: $selection, onDismiss: { reload = UUID() }) { request in
            if request.account.cliLogin {
                CocoCLIAccountSettings(account: request.account, scope: request.scope)
            } else {
                CocoOAuthAccountSettings(account: request.account, scope: request.scope)
            }
        }
        .task(id: ReadKey(scope: current, reload: reload)) { await load() }
    }

    private func load() async {
        rows = []; scope = nil
        guard let captured = CocoSettingsScope(connection) else { status = .disconnected; return }
        status = .loading
        do {
            let (data, response) = try await connection.signedRequest(path: "api/providers/oauth", query: captured.query,
                                                                      stored: captured.server)
            guard captured.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            guard let providers = CocoOAuthAccount.inventory(from: try JSONSerialization.jsonObject(with: data)) else {
                status = .failed; return
            }
            rows = providers; scope = captured
            status = rows.isEmpty ? .empty : .ready
        } catch { if captured.isCurrent(connection) { status = .failed } }
    }
}

private struct CocoOAuthAccountSettings: View {
    let account: CocoOAuthAccount
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var live: CocoOAuthAccount?
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var session: CocoOAuthSession?
    @State private var callback = ""
    @State private var busy = false
    @State private var pollID = UUID()
    @State private var checking = false
    @State private var notice: String?
    @State private var confirmDisconnect = false
    @State private var confirmStart = false
    @State private var confirmLeave = false
    @State private var revoke = false
    @State private var uncertainStart = false

    private var current: Bool { scope == CocoSettingsScope(connection) }
    private var writable: Bool { current && scope.server.baseURL.scheme?.lowercased() == "https" }
    private var route: String { "api/providers/oauth/" + account.id }
    private var blocked: Bool { busy || session != nil }

    var body: some View {
        CocoSettingsPage(title: account.name, onBack: {
            guard !busy else { return }
            if session != nil { confirmLeave = true } else { dismiss() }
        }) {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "person.badge.key", artwork: BrandIcon.provider(account.id, account.name), title: account.name,
                                subtitle: scope.profile + " profile",
                                trailing: current ? live?.state ?? "Checking…" : "Not connected")
            }
            if current {
                if let session {
                    authorization(session)
                } else if let live, status == .ready {
                    if live.canStart && !uncertainStart {
                        CocoSettingsButton(title: "Sign in", busyTitle: "Starting…", busy: busy, enabled: writable) {
                            confirmStart = true
                        }
                    } else if live.inherited {
                        CocoSettingsNote("This sign-in comes from the default profile. Manage it there.")
                    } else if live.environmentKey {
                        CocoSettingsNote("This provider uses an API key. Manage it in API keys.")
                    } else if live.flow == "external" || (live.loggedIn == true && !live.canDisconnect) {
                        CocoSettingsNote("This sign-in is set up on the computer running Hermes. It can't be changed from Coco.")
                    }
                    if live.canDisconnect {
                        CocoSettingsGroup {
                            CocoSettingsRow(title: live.splitSignOut ? "Sign out" : "Disconnect", destructive: true,
                                            action: writable && !busy ? { revoke = !live.splitSignOut; confirmDisconnect = true } : nil)
                            if live.splitSignOut {
                                CocoSettingsDivider()
                                CocoSettingsRow(title: "Revoke access and disconnect", destructive: true,
                                                action: writable && !busy ? { revoke = true; confirmDisconnect = true } : nil)
                            }
                        }
                    }
                }
                CocoSettingsStatusView(status: status, retry: { Task { await refresh() } })
                if !writable { CocoSettingsNote("Connect to Hermes over HTTPS to change provider sign-ins.") }
            } else {
                CocoSettingsNote("The connection or profile changed. Close this page and check the original profile before trying again. A sign-in already started may still finish or expire.")
            }
            if busy { CocoSettingsWorking() }
            if let notice { CocoSettingsNote(notice) }
        }
        .interactiveDismissDisabled(blocked)
        .task { await refresh() }
        .task(id: pollID) { await poll() }
        .onChange(of: current) { _, valid in
            if !valid {
                callback = ""; checking = false; pollID = UUID()
                live = nil; confirmDisconnect = false
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, session != nil, current { pollID = UUID() }
        }
        .onDisappear { callback = "" }
        .confirmationDialog("Sign in to this provider?", isPresented: $confirmStart, titleVisibility: .visible) {
            Button("Continue") { Task { await begin() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll approve Hermes on the provider's website for the \(scope.profile) profile. Signing in may change the default model.")
        }
        .confirmationDialog("Leave sign-in?", isPresented: $confirmLeave, titleVisibility: .visible) {
            if writable, let session {
                Button("Cancel authorization", role: .destructive) { Task { await cancel(session) } }
            }
            Button("Close without confirmed cancellation", role: .destructive) {
                callback = ""; dismiss()
            }
            Button("Keep open", role: .cancel) {}
        } message: {
            Text("Closing alone does not cancel the host's session. Check the original profile if cancellation is not confirmed.")
        }
        .confirmationDialog(revoke ? "Disconnect this provider?" : "Sign out of this provider?",
                            isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button(revoke ? "Disconnect" : "Sign out", role: .destructive) {
                let mode = revoke ? "disconnect" : "sign_out"
                Task { await disconnect(mode: mode) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(revoke ? "Hermes will sign out of \(account.name) in \(scope.profile) and ask the provider to revoke its access. Other profiles using this sign-in are affected too." :
                    "Hermes will sign out of \(account.name) in \(scope.profile). Other profiles using this sign-in are affected too.")
        }
    }

    @ViewBuilder private func authorization(_ session: CocoOAuthSession) -> some View {
        if session.canAuthorize, let url = session.url {
            CocoSettingsGroup(title: "Complete sign-in") {
                if let code = session.userCode {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Your code").font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                        Text(code).font(.title2.monospaced()).textSelection(.enabled)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    .accessibilityElement(children: .combine)
                    CocoSettingsDivider()
                    CocoSettingsRow(icon: "doc.on.doc", title: "Copy code", action: { UIPasteboard.general.setItems(
                        [[UTType.plainText.identifier: code]], options: [.localOnly: true, .expirationDate: session.expiresAt]) })
                    CocoSettingsDivider()
                }
                CocoSettingsRow(icon: "safari", title: "Open sign-in page", subtitle: url.host,
                                action: writable && !busy && Date() < session.expiresAt ? { openURL(url) } : nil)
            }
            CocoSettingsNote("Finish signing in on the provider's website. Continue only if the address belongs to the provider you meant to connect.")
            if session.flow == "pkce" {
                CocoSettingsGroup(title: "If the website shows a code") {
                    CocoSettingsField(placeholder: "Code or full return address", text: $callback, secure: true)
                        .disabled(busy || !writable)
                }
                CocoSettingsNote("Some providers can't return to Hermes on your computer. Paste the code or the address they show you.")
                CocoSettingsButton(title: "Submit code", busyTitle: "Submitting…", busy: busy,
                                   enabled: writable && validCallback) {
                    let code = callback; callback = ""
                    Task { await submit(code: code, session: session) }
                }
            }
        } else {
            CocoSettingsNote("Hermes returned an incomplete or unsafe sign-in link. Cancel this sign-in before trying again.")
        }
        if checking { CocoSettingsWorking("Waiting for you to finish signing in…") }
        CocoSettingsGroup {
            CocoSettingsRow(title: "Check status", action: current && !busy ? { pollID = UUID() } : nil)
            CocoSettingsDivider()
            CocoSettingsRow(title: "Cancel sign-in", destructive: true,
                            action: current && !busy ? { Task { await cancel(session) } } : nil)
        }
    }

    private var validCallback: Bool {
        !callback.isEmpty && callback.count <= 16_384 &&
        callback == callback.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !callback.contains(where: \.isNewline) && !callback.contains("\0")
    }

    private func readAccount() async throws -> CocoOAuthAccount? {
        let (data, response) = try await connection.signedRequest(path: "api/providers/oauth", query: scope.query, stored: scope.server)
        guard scope.isCurrent(connection) else { return nil }
        guard let http = response as? HTTPURLResponse else { status = .failed; return nil }
        guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return nil }
        guard let rows = CocoOAuthAccount.inventory(from: try JSONSerialization.jsonObject(with: data)),
              let row = rows.first(where: { $0.id == account.id }) else { status = .failed; return nil }
        status = .ready
        return row
    }

    private func refresh() async {
        guard current else { return }
        status = .loading
        do { let row = try await readAccount(); if scope.isCurrent(connection) { live = row } }
        catch { if scope.isCurrent(connection) { status = .failed; live = nil } }
    }

    private func begin() async {
        guard writable, !busy, session == nil, !uncertainStart else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            guard let row = try await readAccount(), scope.isCurrent(connection), row.canStart else {
                notice = "The provider's status changed. Reopen this page."; return
            }
            let (data, response) = try await connection.signedRequest(path: route + "/start", method: "POST",
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                uncertainStart = true
                notice = "The host did not confirm a usable authorization session. Check the original profile before retrying."; return
            }
            guard let started = CocoOAuthSession.parse(object, expectedFlow: row.flow) else {
                // Retain a safe handle for cancellation even when the host
                // returned malformed timing or authorization metadata.
                if let id = object["session_id"] as? String, CocoOAuthAccount.safeIdentifier(id) {
                    session = CocoOAuthSession(id: id, flow: row.flow, url: nil, userCode: nil,
                                               expiresAt: Date(), pollInterval: 5)
                }
                uncertainStart = true
                notice = "Hermes returned an unsupported authorization session. Cancel it if possible, otherwise check the original profile."
                return
            }
            live = row; session = started; pollID = UUID()
        } catch {
            if scope.isCurrent(connection) {
                uncertainStart = true
                notice = "The start result is unknown. Check the original profile before trying again."
            }
        }
    }

    private func poll() async {
        guard let session, current else { return }
        checking = true
        defer { if self.session?.id == session.id { checking = false } }
        // Bound each foreground polling task; the host owns expiry.
        let deadline = min(session.expiresAt, Date().addingTimeInterval(3600))
        var failures = 0
        while !Task.isCancelled, scope.isCurrent(connection), self.session?.id == session.id {
            if busy {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                continue
            }
            do {
                let (data, response) = try await connection.signedRequest(path: route + "/poll/" + session.id,
                    query: scope.query, stored: scope.server)
                guard scope.isCurrent(connection), self.session?.id == session.id else { return }
                if busy { continue }
                if (response as? HTTPURLResponse)?.statusCode == 404 {
                    await finish(session, message: "Authorization is no longer available. Check the reported account status.")
                    return
                }
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      object["session_id"] as? String == session.id,
                      let state = object["status"] as? String else {
                    notice = "Could not verify authorization. Check status again or cancel."
                    return
                }
                failures = 0
                switch state {
                case "approved":
                    await finish(session, approved: true); return
                case "pending": break
                case "denied", "expired", "error", "cancelled":
                    await finish(session, message: "Authorization did not complete. Check the reported account status.")
                    return
                default:
                    notice = "Hermes returned an unknown authorization status. Check again or cancel."; return
                }
            } catch {
                guard scope.isCurrent(connection), self.session?.id == session.id else { return }
                failures += 1
                if failures >= 3 { notice = "Connection interrupted. Check status again or cancel."; return }
            }
            if Date() >= deadline {
                notice = "The authorization window ended. Check status or cancel the host session."; return
            }
            do { try await Task.sleep(for: .seconds(session.pollInterval)) } catch { return }
        }
    }

    private func finish(_ session: CocoOAuthSession, approved: Bool = false, message: String? = nil) async {
        guard scope.isCurrent(connection), self.session?.id == session.id else { return }
        // Keep the detail blocked while verifying the final state.
        busy = true
        defer { busy = false }
        self.session = nil; callback = ""; checking = false
        await refresh()
        guard scope.isCurrent(connection) else { return }
        if approved {
            notice = live?.loggedIn == true && live?.inherited == false ? "Authorization confirmed by Hermes." :
                "Authorization completed, but the account status could not be verified. Refresh before retrying."
        } else { notice = message }
    }

    private func submit(code: String, session: CocoOAuthSession) async {
        guard writable, !busy, self.session?.id == session.id, session.flow == "pkce",
              Date() < session.expiresAt else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            let (data, response) = try await connection.signedRequest(path: route + "/submit", method: "POST",
                json: ["session_id": session.id, "code": code], query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection), self.session?.id == session.id else { return }
            if (response as? HTTPURLResponse)?.statusCode == 200,
               let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               receipt["ok"] as? Bool == true, receipt["status"] as? String == "approved" {
                await finish(session, approved: true)
            } else {
                notice = "Hermes has not confirmed authorization. Check the session status before retrying."
                pollID = UUID()
            }
        } catch {
            if scope.isCurrent(connection) {
                notice = "The submission result is unknown. Check the session status before retrying."
                pollID = UUID()
            }
        }
    }

    private func cancel(_ session: CocoOAuthSession) async {
        guard writable, !busy, self.session?.id == session.id else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            let (data, response) = try await connection.signedRequest(path: "api/providers/oauth/sessions/" + session.id,
                method: "DELETE", query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection), self.session?.id == session.id else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, receipt["session_id"] as? String == session.id else {
                notice = "Cancellation was not confirmed. Check the authorization status."; return
            }
            await finish(session, message: "The host accepted cancellation. If sign-in had already completed, it may still be active; check the account status.")
        } catch { if scope.isCurrent(connection) { notice = "Cancellation is unconfirmed. Check status or retry cancellation." } }
    }

    private func disconnect(mode: String) async {
        guard writable, !busy, session == nil, mode == "sign_out" || mode == "disconnect" else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            guard let row = try await readAccount(), scope.isCurrent(connection), row.canDisconnect,
                  mode != "sign_out" || row.splitSignOut else {
                notice = "Disconnection is not supported for the current sign-in."; return
            }
            let (data, response) = try await connection.signedRequest(path: route, method: "DELETE",
                query: scope.query + [URLQueryItem(name: "mode", value: mode)], stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, receipt["provider"] as? String == account.id else {
                notice = "Hermes did not confirm disconnection. Refresh before trying again."; await refresh(); return
            }
            await refresh()
            guard scope.isCurrent(connection) else { return }
            if live?.loggedIn == false {
                notice = "Hermes confirms the account is signed out."
                if mode == "disconnect", receipt["revoked"] as? Bool == false {
                    notice = "Hermes confirms sign-out, but provider authorization revocation was not confirmed."
                }
            } else {
                notice = "Hermes accepted the request, but the account is still signed in or its status is unverified. It may have another credential."
            }
        } catch {
            if scope.isCurrent(connection) { notice = "The disconnection result is unknown. Refresh before trying again."; await refresh() }
        }
    }
}


// MARK: - Custom model endpoints

struct CocoCustomEndpoint: Identifiable, Equatable {
    let id: String
    let name: String
    let baseURL: String
    let model: String
    let mode: String
    let discovers: Bool
    let hasKey: Bool
    let isCurrent: Bool
    let source: String

    static let route = "api/providers/custom-endpoints"
    static let modes = ["", "chat_completions", "codex_responses", "anthropic_messages"]

    static func modeLabel(_ value: String) -> String {
        switch value {
        case "chat_completions": "OpenAI Chat Completions"
        case "codex_responses": "OpenAI Responses"
        case "anthropic_messages": "Anthropic Messages"
        default: "Detect automatically"
        }
    }

    /// The identifier Hermes stores a new provider under, derived from its
    /// name the same way the host slugs it, and unused in this profile.
    static func newID(name: String, existing: [String]) -> String {
        var slug = ""
        var pendingDash = false
        for scalar in name.unicodeScalars {
            if CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-").contains(scalar) {
                if pendingDash { slug.append("-") }
                pendingDash = false
                slug.unicodeScalars.append(scalar)
            } else {
                pendingDash = true
            }
        }
        slug = String(slug.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "-_")).prefix(48))
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        if slug.isEmpty { slug = "custom-provider" }
        let taken = Set(existing.map { $0.lowercased() })
        guard taken.contains(slug) else { return slug }
        var index = 2
        while taken.contains("\(slug)-\(index)") { index += 1 }
        return "\(slug)-\(index)"
    }

    static func inventory(_ object: Any) -> [Self]? {
        guard let rows = (object as? [String: Any])?["endpoints"] as? [[String: Any]] else { return nil }
        var result: [Self] = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty,
                  let name = row["name"] as? String,
                  let url = row["base_url"] as? String,
                  let model = row["model"] as? String,
                  let mode = row["api_mode"] as? String,
                  let discovers = row["discover_models"] as? Bool,
                  let hasKey = row["has_api_key"] as? Bool,
                  let isCurrent = row["is_current"] as? Bool,
                  let source = row["source"] as? String,
                  !result.contains(where: { $0.id == id }) else { return nil }
            result.append(Self(id: id, name: name, baseURL: url, model: model, mode: mode,
                               discovers: discovers, hasKey: hasKey, isCurrent: isCurrent, source: source))
        }
        return result
    }

    static func validText(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.count <= limit &&
        value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
        value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func endpointURL(_ value: String) -> String? {
        guard validText(value, limit: 2048),
              let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.url != nil else { return nil }
        var normalized = value
        while normalized.hasSuffix("/") { normalized.removeLast() }
        return normalized
    }

    var editable: Bool {
        // Do not change the live route or convert a direct model configuration.
        !isCurrent && ["providers", "custom_providers"].contains(source) &&
        id.range(of: "^[A-Za-z0-9_-][A-Za-z0-9_.:-]{0,127}$", options: .regularExpression) != nil &&
        Self.endpointURL(baseURL) != nil && Self.modes.contains(mode)
    }

    static func payload(id: String, name: String, url: String, model: String, mode: String,
                        discovers: Bool, secret: String, original: Self?) -> [String: Any]? {
        guard validText(name, limit: 100), validText(model, limit: 256),
              let normalized = endpointURL(url), modes.contains(mode),
              original.map({ $0.editable && $0.id == id && $0.name == name && endpointURL($0.baseURL) == normalized }) ?? true,
              secret.isEmpty || (CocoProviderKey.validSecret(secret) && !secret.hasPrefix("${") &&
                                 URLComponents(string: normalized)?.scheme?.lowercased() == "https") else { return nil }
        var body: [String: Any] = ["id": id, "name": name, "base_url": normalized, "model": model,
                                   "api_mode": mode, "discover_models": discovers, "make_default": false]
        // Omission preserves an existing credential. An empty string would clear it.
        if !secret.isEmpty { body["api_key"] = secret }
        return body
    }

    func matches(_ body: [String: Any], prior: Self?) -> Bool {
        id == body["id"] as? String && name == body["name"] as? String &&
        Self.endpointURL(baseURL) == body["base_url"] as? String &&
        model == body["model"] as? String && mode == body["api_mode"] as? String &&
        discovers == body["discover_models"] as? Bool &&
        hasKey == (body["api_key"] != nil || prior?.hasKey == true)
    }
}

private struct CocoCustomProvidersPage: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        CocoSettingsPage(title: "Custom providers", onBack: { dismiss() }) {
            CocoSettingsNote("Connect Hermes to your own OpenAI-compatible or Anthropic-compatible model server.")
            CocoCustomEndpointsSection(onChanged: {})
        }
    }
}

private struct CocoCustomEndpointsSection: View {
    let onChanged: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @State private var rows: [CocoCustomEndpoint] = []
    @State private var loaded: CocoSettingsScope?
    @State private var status: CocoSettingsReadStatus = .disconnected
    @State private var reload = UUID()
    @State private var notice: String?
    @State private var noticeScope: CocoSettingsScope?
    @State private var editor: Editor?
    private struct ReadKey: Equatable {
        let scope: CocoSettingsScope?
        let reload: UUID
    }
    private struct Editor: Identifiable {
        let id = UUID()
        let scope: CocoSettingsScope
        let endpoint: CocoCustomEndpoint?
        let existing: [String]
    }

    var body: some View {
        let current = CocoSettingsScope(connection)
        VStack(alignment: .leading, spacing: 24) {
            if let scope = loaded, scope == current, status == .ready {
                let secure = scope.server.baseURL.scheme?.lowercased() == "https"
                CocoSettingsGroup(title: "Saved providers") {
                    ForEach(rows) { endpoint in
                        CocoSettingsRow(icon: "server.rack", artwork: BrandIcon.provider(endpoint.name), title: endpoint.name.isEmpty ? endpoint.id : endpoint.name,
                                        subtitle: endpoint.model.isEmpty ? "No model chosen" : endpoint.model,
                                        trailing: endpoint.isCurrent ? "Default" : nil,
                                        action: { editor = Editor(scope: scope, endpoint: endpoint, existing: rows.map(\.id)) })
                        CocoSettingsDivider(leading: 62)
                    }
                    CocoSettingsRow(icon: "plus", title: "Add custom provider",
                                    action: secure ? { editor = Editor(scope: scope, endpoint: nil, existing: rows.map(\.id)) } : nil)
                }
                if !secure {
                    CocoSettingsNote("Connect to Hermes over HTTPS to add or change custom providers.")
                }
            } else {
                CocoSettingsStatusView(status: current == nil ? .disconnected : status, retry: { reload = UUID() })
            }
            if let notice, noticeScope == current { CocoSettingsNote(notice) }
        }
        .sheet(item: $editor, onDismiss: { reload = UUID() }) { request in
            CocoCustomEndpointEditor(scope: request.scope, original: request.endpoint, existingIDs: request.existing) {
                notice = $0
                noticeScope = request.scope
                onChanged()
            }
        }
        .task(id: ReadKey(scope: current, reload: reload)) { await load() }
    }

    private func load() async {
        rows = []; loaded = nil
        guard let scope = CocoSettingsScope(connection) else { status = .disconnected; return }
        status = .loading
        do {
            let (data, response) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route, query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            guard let list = CocoCustomEndpoint.inventory(try JSONSerialization.jsonObject(with: data)) else {
                status = .failed; return
            }
            rows = list; loaded = scope; status = .ready
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }
}

private struct CocoCustomEndpointEditor: View {
    let scope: CocoSettingsScope
    let original: CocoCustomEndpoint?
    var existingIDs: [String] = []
    let onResult: (String) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var model = ""
    @State private var mode = ""
    @State private var discovers = true
    @State private var secret = ""
    @State private var busy = false
    @State private var attempted = false
    @State private var confirmSave = false
    @State private var confirmProbe = false
    @State private var confirmActivate = false
    @State private var confirmRemove = false
    @State private var problem: String?
    @State private var probeModels: [String] = []
    @State private var initialized = false

    private var current: Bool {
        scope == CocoSettingsScope(connection) && scope.server.baseURL.scheme?.lowercased() == "https"
    }
    private var newID: String { CocoCustomEndpoint.newID(name: name, existing: existingIDs) }
    private var bodyToSave: [String: Any]? {
        CocoCustomEndpoint.payload(id: original?.id ?? newID, name: name, url: url, model: model,
                                   mode: mode, discovers: discovers, secret: secret, original: original)
    }
    /// The live default and hand-written direct routes are shown, not edited.
    private var readOnly: Bool { original.map { !$0.editable } ?? false }
    private var enabled: Bool { current && !busy && !attempted && !readOnly }
    /// Identifiers Coco may place in a request path.
    private var routable: Bool {
        guard let original, !original.isCurrent, ["providers", "custom_providers"].contains(original.source) else { return false }
        return original.id.range(of: "^[A-Za-z0-9_-][A-Za-z0-9_.:-]{0,127}$", options: .regularExpression) != nil
    }
    private var modeOptions: [(value: String, label: String)] {
        var values = CocoCustomEndpoint.modes
        if !values.contains(mode) { values.append(mode) }
        return values.map { (value: $0, label: CocoCustomEndpoint.modeLabel($0)) }
    }

    var body: some View {
        CocoSettingsPage(title: original == nil ? "New provider" : (original?.name.isEmpty == false ? original?.name ?? "" : "Custom provider"),
                         onBack: { if !busy { secret = ""; dismiss() } }) {
            CocoSettingsGroup(title: "Server") {
                CocoSettingsField(placeholder: "Name, e.g. Home server", text: $name, literal: false)
                    .disabled(original != nil)
                CocoSettingsDivider()
                CocoSettingsField(placeholder: "Address, e.g. https://example.com/v1", text: $url, keyboard: .URL)
                    .disabled(original != nil)
                CocoSettingsDivider()
                CocoSettingsField(placeholder: "Model name", text: $model)
                CocoSettingsDivider()
                CocoSettingsPicker(title: "API format", selection: $mode, options: modeOptions)
                CocoSettingsDivider()
                CocoSettingsToggle(title: "Find models automatically", subtitle: "Hermes lists the models this server offers.",
                                   isOn: $discovers)
            }.disabled(!enabled)
            if readOnly {
                CocoSettingsNote(original?.isCurrent == true
                    ? "This provider is the current default, so it can't be edited here. Choose another default model first."
                    : "This provider was set up by hand on Hermes and can't be edited from Coco.")
            } else if original != nil {
                CocoSettingsNote("The name and address of a saved provider can't be changed. Add a new provider instead.")
            }
            if !readOnly {
                CocoSettingsGroup(title: "API key") {
                    CocoSettingsField(placeholder: original?.hasKey == true ? "New key (optional)" : "Key (optional)",
                                      text: $secret, secure: true)
                        .disabled(!enabled)
                }
                CocoSettingsNote(original?.hasKey == true
                    ? "A key is saved. Leave this empty to keep it. The saved key is never shown."
                    : "Only needed if the server asks for one. A key can be sent only when Hermes and the server both use HTTPS.")
                if !probeModels.isEmpty {
                    CocoSettingsGroup(title: "Models on this server") {
                        ForEach(probeModels, id: \.self) { value in
                            if value != probeModels.first { CocoSettingsDivider() }
                            CocoSettingsRow(title: value, trailing: value == model ? "Selected" : nil,
                                            action: enabled ? { model = value } : nil)
                        }
                    }
                    CocoSettingsNote("Tap a model to use it. Finding a model does not prove it can generate replies.")
                }
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "checkmark.circle", title: "Test connection",
                                    action: enabled && bodyToSave != nil ? { confirmProbe = true } : nil)
                }
                CocoSettingsButton(title: original == nil ? "Add provider" : "Save changes", busyTitle: "Checking Hermes…",
                                   busy: busy, enabled: enabled && bodyToSave != nil) { confirmSave = true }
            }
            if routable {
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "star", title: "Use as default model",
                                    subtitle: original?.model.isEmpty == false ? original?.model : nil,
                                    action: current && !busy && !attempted && original?.model.isEmpty == false ? { confirmActivate = true } : nil)
                    CocoSettingsDivider()
                    CocoSettingsRow(title: "Remove provider", destructive: true,
                                    action: current && !busy && !attempted ? { confirmRemove = true } : nil)
                }
            }
            if busy && readOnly { CocoSettingsWorking() }
            if let problem { CocoSettingsNote(problem) }
            if !current { CocoSettingsNote("Changes need an HTTPS connection to the same Hermes profile. Close this page if the connection changed.") }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            if let original {
                name = original.name; url = original.baseURL; model = original.model
                mode = original.mode; discovers = original.discovers
            }
        }
        .onChange(of: current) { _, valid in
            if !valid { secret = ""; confirmSave = false; confirmProbe = false; confirmActivate = false; confirmRemove = false; probeModels = [] }
        }
        .onChange(of: url) { _, _ in probeModels = [] }
        .onChange(of: mode) { _, _ in probeModels = [] }
        .onChange(of: secret) { _, _ in probeModels = [] }
        .onDisappear { secret = "" }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Test this connection?", isPresented: $confirmProbe, titleVisibility: .visible) {
            Button("Test connection") { Task { await probe() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes will contact this server with any key you just entered. The test may send a short model request, which can cost money. A saved key is not used.")
        }
        .confirmationDialog(original == nil ? "Add this provider?" : "Save changes?", isPresented: $confirmSave, titleVisibility: .visible) {
            Button(original == nil ? "Add provider" : "Save changes") { Task { await save() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This changes the provider settings for \(scope.profile). It doesn't become the default model. Once you choose it, this server receives your conversations.")
        }
        .confirmationDialog("Use this provider by default?", isPresented: $confirmActivate, titleVisibility: .visible) {
            Button("Use as default model") { Task { await activate() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("New conversations in \(scope.profile) will use \(original?.model ?? "this model") on \(original?.name ?? "this server"), which will receive their content.")
        }
        .confirmationDialog("Remove this provider?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove provider", role: .destructive) { Task { await remove() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes will delete \(original?.name ?? "this provider") and its saved key from \(scope.profile). Task models using it may stop working.")
        }
    }

    private func activate() async {
        guard let original, routable, current, scope.isCurrent(connection), !busy, !attempted else { return }
        busy = true; attempted = true; problem = nil
        defer { busy = false }
        do {
            let (data, response) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route + "/" + original.id + "/activate", method: "POST",
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true,
                  let provider = receipt["provider"] as? String, let chosen = receipt["model"] as? String else {
                problem = "Hermes did not confirm the change. Check the default model before trying again."; return
            }
            let (info, infoResponse) = try await connection.signedRequest(path: "api/model/info", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (infoResponse as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: info) as? [String: Any],
                  object["model"] as? String == chosen, object["provider"] as? String == provider else {
                problem = "Hermes accepted the change, but the default model could not be confirmed. Check it before trying again."; return
            }
            onResult("New conversations now use \(chosen) on \(original.name.isEmpty ? original.id : original.name).")
            dismiss()
        } catch { if scope.isCurrent(connection) { problem = "The result is unknown. Check the default model before trying again." } }
    }

    private func remove() async {
        guard let original, routable, current, scope.isCurrent(connection), !busy, !attempted else { return }
        busy = true; attempted = true; problem = nil
        defer { busy = false }
        do {
            let (before, beforeResponse) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route, query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (beforeResponse as? HTTPURLResponse)?.statusCode == 200,
                  let live = CocoCustomEndpoint.inventory(try JSONSerialization.jsonObject(with: before)),
                  let row = live.first(where: { $0.id == original.id }), !row.isCurrent else {
                problem = "This provider changed or is now the default. Reopen the list before removing it."; return
            }
            let (data, response) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route + "/" + original.id, method: "DELETE",
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true else {
                problem = "Removal was not confirmed. Reopen the provider list to check."; return
            }
            let (after, afterResponse) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route, query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (afterResponse as? HTTPURLResponse)?.statusCode == 200,
                  let list = CocoCustomEndpoint.inventory(try JSONSerialization.jsonObject(with: after)),
                  !list.contains(where: { $0.id == original.id }) else {
                problem = "Hermes accepted the removal, but the provider list could not confirm it. Reopen the list to check."; return
            }
            onResult("\(original.name.isEmpty ? original.id : original.name) removed.")
            dismiss()
        } catch { if scope.isCurrent(connection) { problem = "The result is unknown. Reopen the provider list to check." } }
    }

    private func probe() async {
        guard enabled, scope.isCurrent(connection), let body = bodyToSave else { return }
        busy = true; problem = nil; probeModels = []
        defer { busy = false }
        do {
            let (data, response) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route + "/validate", method: "POST", json: body,
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ok = object["ok"] as? Bool else {
                problem = "Hermes could not test this server."; return
            }
            var seen = Set<String>()
            probeModels = Array((object["models"] as? [String] ?? []).filter {
                CocoCustomEndpoint.validText($0, limit: 256) && seen.insert($0).inserted
            }.prefix(50))
            let detail = (object["message"] as? String).flatMap { CocoCustomEndpoint.validText($0, limit: 600) ? $0 : nil }
            problem = ok ? "Connection works. Hermes has not yet generated a reply with it." :
                (detail.map { "Test didn't pass: " + $0 } ?? "Test didn't pass. Check the address, API format and key.")
        } catch { if scope.isCurrent(connection) { problem = "The test result is unknown. Try again." } }
    }

    private func save() async {
        guard enabled, scope.isCurrent(connection), let body = bodyToSave else { return }
        busy = true; attempted = true; problem = nil; secret = ""
        defer { busy = false }
        do {
            let (before, beforeResponse) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route, query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (beforeResponse as? HTTPURLResponse)?.statusCode == 200,
                  let live = CocoCustomEndpoint.inventory(try JSONSerialization.jsonObject(with: before)),
                  live.first(where: { $0.id == (original?.id ?? newID) }) == original,
                  !live.contains(where: { $0.id != original?.id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                problem = "The provider list changed or that name is already used. Reopen this page."; return
            }
            let (data, response) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route, method: "POST", json: body,
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, receipt["id"] as? String == body["id"] as? String else {
                problem = "Save was not confirmed. Reopen the provider list before trying again."; return
            }
            let (after, afterResponse) = try await connection.signedRequest(
                path: CocoCustomEndpoint.route, query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (afterResponse as? HTTPURLResponse)?.statusCode == 200,
                  let list = CocoCustomEndpoint.inventory(try JSONSerialization.jsonObject(with: after)),
                  let saved = list.first(where: { $0.id == body["id"] as? String }),
                  saved.matches(body, prior: original) else {
                problem = "Hermes accepted the request, but the saved configuration could not be verified. Reopen the provider list."; return
            }
            onResult(original == nil
                ? "\(name) added. Open it and choose Use as default model when you're ready."
                : "\(name) saved. Hermes confirmed the settings; the key itself has not been tested.")
            dismiss()
        } catch { if scope.isCurrent(connection) { problem = "Save outcome is unconfirmed. Reopen the provider list before retrying." } }
    }
}


// MARK: - Auxiliary model assignments

struct CocoAuxiliaryTask: Identifiable, Equatable {
    let id: String
    let label: String
    let hint: String
    let provider: String
    let model: String
    let baseURL: String
    let effort: String?
    let inheritedFrom: String?
    let effectiveProvider: String?
    let effectiveModel: String?

    static let route = "api/model/auxiliary"
    static let efforts = ["inherit", "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    static func validTask(_ id: String) -> Bool {
        id != "__reset__" && id.range(of: "^[a-z0-9][a-z0-9_.-]{0,127}$", options: .regularExpression) != nil
    }

    var editable: Bool { Self.validTask(id) && baseURL.isEmpty }

    var assignmentLabel: String {
        if provider == "auto" && model.isEmpty {
            if let inheritedFrom { return "Automatic, same as " + Self.builtinLabel(inheritedFrom).label }
            return "Automatic"
        }
        return [model, provider].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Plain names for the host's built-in task slots; plugin tasks bring their own.
    static func builtinLabel(_ task: String) -> (label: String, hint: String) {
        switch task {
        case "vision": ("Image understanding", "Describes images and screenshots.")
        case "compression": ("Conversation summaries", "Shortens long conversations so they fit.")
        case "approval": ("Approval checks", "Decides which actions are safe to approve automatically.")
        case "mcp": ("Connector tools", "Picks tools from connected services.")
        case "title_generation": ("Chat titles", "Names new conversations.")
        case "review": ("Reviews", "Runs the review helper.")
        case "voice_chat": ("Voice replies", "Writes spoken replies in voice mode.")
        case "triage_specifier": ("Task details", "Fills in details for board tasks.")
        case "kanban_decomposer": ("Task breakdown", "Splits board tasks into smaller steps.")
        case "profile_describer": ("Profile descriptions", "Writes descriptions for profiles.")
        case "curator": ("Skill review", "Reviews how skills are used.")
        default: (task.replacingOccurrences(of: "_", with: " ").capitalized, "")
        }
    }

    static func inventory(_ object: Any) -> [Self]? {
        guard let rows = (object as? [String: Any])?["tasks"] as? [[String: Any]] else { return nil }
        var result: [Self] = []
        for row in rows {
            guard let task = row["task"] as? String, !task.isEmpty,
                  let provider = row["provider"] as? String,
                  let model = row["model"] as? String,
                  let baseURL = row["base_url"] as? String,
                  !result.contains(where: { $0.id == task }) else { return nil }
            let effective = row["effective"] as? [String: Any]
            let builtin = builtinLabel(task)
            result.append(Self(id: task, label: (row["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? builtin.label,
                               hint: (row["hint"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? builtin.hint,
                               provider: provider, model: model,
                               baseURL: baseURL, effort: (row["reasoning_effort"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                               inheritedFrom: row["inherit_from"] as? String,
                               effectiveProvider: effective?["provider"] as? String,
                               effectiveModel: effective?["model"] as? String))
        }
        return result
    }

    func assignment(provider: String, model: String, effortSelection: String, catalog: [CocoAuxiliaryProvider],
                    profile: String, confirmed: Bool = false) -> [String: Any]? {
        guard editable, !profile.isEmpty, effortSelection == "keep" || Self.efforts.contains(effortSelection),
              provider == "auto" ? model.isEmpty : catalog.contains(where: { $0.id == provider && $0.models.contains(model) }) else { return nil }
        var body: [String: Any] = ["scope": "auxiliary", "task": id, "provider": provider,
                                   "model": model, "profile": profile, "confirm_expensive_model": confirmed]
        if effortSelection == "inherit" { body["reasoning_effort"] = NSNull() }
        else if effortSelection != "keep" { body["reasoning_effort"] = effortSelection }
        return body
    }

    func matches(_ body: [String: Any], prior: Self) -> Bool {
        guard id == body["task"] as? String, provider == body["provider"] as? String,
              model == body["model"] as? String, baseURL.isEmpty else { return false }
        if body["reasoning_effort"] is NSNull { return effort == nil }
        if let requested = body["reasoning_effort"] as? String { return effort == requested }
        return effort == prior.effort
    }
}

struct CocoAuxiliaryProvider: Identifiable, Equatable {
    let id: String
    let name: String
    let models: [String]

    static func inventory(_ object: Any) -> [Self]? {
        guard let rows = (object as? [String: Any])?["providers"] as? [[String: Any]] else { return nil }
        var result: [Self] = []
        for row in rows {
            guard let slug = row["slug"] as? String,
                  slug.range(of: "^[a-z0-9][a-z0-9_-]{0,127}$", options: .regularExpression) != nil,
                  !["auto", "custom", "moa"].contains(slug),
                  row["is_user_defined"] as? Bool == false,
                  row["authenticated"] as? Bool != false,
                  !["virtual", "canonical", "configured-current", "local-runtime"].contains(row["source"] as? String ?? ""),
                  let models = row["models"] as? [String] else { continue }
            var seen = Set<String>()
            let available = models.filter {
                CocoCustomEndpoint.validText($0, limit: 256) && seen.insert($0).inserted
            }
            guard !available.isEmpty, !result.contains(where: { $0.id == slug }) else { continue }
            result.append(Self(id: slug, name: row["name"] as? String ?? slug, models: available))
        }
        return result
    }
}

private struct CocoTaskModelsPage: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        CocoSettingsPage(title: "Task models", onBack: { dismiss() }) {
            CocoSettingsNote("Hermes can use a different model for background jobs like naming chats or reading images. Automatic lets Hermes choose.")
            CocoAuxiliaryModelsSection()
        }
    }
}

private struct CocoAuxiliaryModelsSection: View {
    @EnvironmentObject private var connection: HermesConnection
    @State private var rows: [CocoAuxiliaryTask] = []
    @State private var loaded: CocoSettingsScope?
    @State private var status: CocoSettingsReadStatus = .disconnected
    @State private var reload = UUID()
    @State private var editor: Editor?
    @State private var noticeScope: CocoSettingsScope?
    @State private var notice: String?
    private struct ReadKey: Equatable {
        let scope: CocoSettingsScope?
        let reload: UUID
    }
    private struct Editor: Identifiable {
        let id = UUID()
        let scope: CocoSettingsScope
        let task: CocoAuxiliaryTask
    }

    var body: some View {
        let current = CocoSettingsScope(connection)
        VStack(alignment: .leading, spacing: 24) {
            if let scope = loaded, scope == current, status == .ready {
                let secure = scope.server.baseURL.scheme?.lowercased() == "https"
                CocoSettingsGroup(title: "Tasks") {
                    if rows.isEmpty { CocoSettingsRow(title: "Hermes reported no tasks") }
                    ForEach(rows) { task in
                        if task.id != rows.first?.id { CocoSettingsDivider() }
                        CocoSettingsRow(title: task.label,
                                        subtitle: task.editable ? task.assignmentLabel : task.assignmentLabel.replacingOccurrences(of: " · custom", with: "") + " · custom server",
                                        action: task.editable && secure ? { editor = Editor(scope: scope, task: task) } : nil)
                    }
                }
                CocoSettingsNote(secure
                    ? "Tasks pointed at a custom server address were set up on Hermes and can't be changed here."
                    : "Connect to Hermes over HTTPS to change task models.")
            } else {
                CocoSettingsStatusView(status: current == nil ? .disconnected : status, retry: { reload = UUID() })
            }
            if let notice, noticeScope == current { CocoSettingsNote(notice) }
        }
        .sheet(item: $editor, onDismiss: { reload = UUID() }) { request in
            CocoAuxiliaryModelEditor(scope: request.scope, original: request.task) {
                noticeScope = request.scope; notice = $0
            }
        }
        .task(id: ReadKey(scope: current, reload: reload)) { await load() }
    }

    private func load() async {
        rows = []; loaded = nil
        guard let scope = CocoSettingsScope(connection) else { status = .disconnected; return }
        status = .loading
        do {
            let (data, response) = try await connection.signedRequest(
                path: CocoAuxiliaryTask.route, query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            guard let list = CocoAuxiliaryTask.inventory(try JSONSerialization.jsonObject(with: data)) else {
                status = .failed; return
            }
            rows = list; loaded = scope; status = .ready
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }
}

private struct CocoAuxiliaryModelEditor: View {
    let scope: CocoSettingsScope
    let original: CocoAuxiliaryTask
    let onResult: (String) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var providers: [CocoAuxiliaryProvider] = []
    @State private var provider = ""
    @State private var model = ""
    @State private var effort = "keep"
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var reload = UUID()
    @State private var initialized = false
    @State private var busy = false
    @State private var attempted = false
    @State private var confirmSave = false
    @State private var confirmCost = false
    @State private var costWarning = ""
    @State private var problem: String?

    private var current: Bool {
        scope == CocoSettingsScope(connection) && scope.server.baseURL.scheme?.lowercased() == "https"
    }
    private var selectedModels: [String] { providers.first(where: { $0.id == provider })?.models ?? [] }
    private var enabled: Bool { current && status == .ready && !busy && !attempted && !confirmCost }
    private var validAssignment: Bool {
        original.assignment(provider: provider, model: model, effortSelection: effort,
                            catalog: providers, profile: scope.profile) != nil
    }

    private var providerOptions: [(value: String, label: String)] {
        var options: [(value: String, label: String)] = [(value: "auto", label: "Automatic")]
        if provider != "auto" && !providers.contains(where: { $0.id == provider }) {
            options.append((value: provider, label: provider.isEmpty ? "Choose a provider" : provider + " (not available)"))
        }
        return options + providers.map { (value: $0.id, label: $0.name) }
    }
    private var modelOptions: [(value: String, label: String)] {
        var options: [(value: String, label: String)] = []
        if !selectedModels.contains(model) {
            options.append((value: model, label: model.isEmpty ? "Choose a model" : model + " (not available)"))
        }
        return options + selectedModels.map { (value: $0, label: $0) }
    }
    private var effortOptions: [(value: String, label: String)] {
        [(value: "keep", label: "Keep current")] + CocoAuxiliaryTask.efforts.map { (value: $0, label: CocoReasoningLabel.text($0)) }
    }

    var body: some View {
        CocoSettingsPage(title: original.label, onBack: { if !busy { dismiss() } }) {
            if !original.hint.isEmpty { CocoSettingsNote(original.hint) }
            CocoSettingsGroup(title: "Now") {
                CocoSettingsRow(title: "Model", trailing: original.assignmentLabel)
                if let effective = original.effectiveModel, !effective.isEmpty {
                    CocoSettingsDivider()
                    CocoSettingsRow(title: "Currently runs on", trailing: [effective, original.effectiveProvider ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                }
                CocoSettingsDivider()
                CocoSettingsRow(title: "Reasoning", trailing: original.effort.map(CocoReasoningLabel.text) ?? "Same as main model")
            }
            CocoSettingsGroup(title: "Change") {
                CocoSettingsPicker(title: "Provider", selection: $provider, options: providerOptions)
                if provider != "auto" {
                    CocoSettingsDivider()
                    CocoSettingsPicker(title: "Model", selection: $model, options: modelOptions)
                }
                CocoSettingsDivider()
                CocoSettingsPicker(title: "Reasoning", selection: $effort, options: effortOptions)
            }.disabled(!enabled)
            CocoSettingsStatusView(status: current ? status : .disconnected, retry: { reload = UUID() })
            CocoSettingsNote("Applies to the \(scope.profile) profile. Automatic lets Hermes pick. The provider you choose receives this task's content and may charge for it.")
            CocoSettingsButton(title: "Save", busyTitle: "Saving…", busy: busy, enabled: enabled && validAssignment) {
                confirmSave = true
            }
            if let problem { CocoSettingsNote(problem) }
            if !current { CocoSettingsNote("Changes need an HTTPS connection to the same Hermes profile. Close this page if the connection changed.") }
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true; provider = original.provider; model = original.model
        }
        .onChange(of: provider) { old, new in
            if !initialized || old.isEmpty || (new == original.provider && model == original.model) { return }
            model = ""
        }
        .onChange(of: current) { _, valid in
            if !valid { confirmSave = false; confirmCost = false; providers = [] }
        }
        .interactiveDismissDisabled(busy)
        .task(id: reload) { await loadProviders() }
        .confirmationDialog("Change this task's model?", isPresented: $confirmSave, titleVisibility: .visible) {
            Button("Save") { Task { await save(confirmed: false) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only \(original.label) in \(scope.profile) changes. Moving it to another provider can clear its previous server key.")
        }
        .alert("This model may be expensive", isPresented: $confirmCost) {
            Button("Continue") { Task { await save(confirmed: true) } }
            Button("Cancel", role: .cancel) { attempted = false }
        } message: { Text(costWarning) }
    }

    private func loadProviders() async {
        guard current, !busy, !attempted, scope.isCurrent(connection) else { return }
        status = .loading
        providers = []
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/model/options", query: scope.query + [URLQueryItem(name: "explicit_only", value: "true")],
                stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            guard let list = CocoAuxiliaryProvider.inventory(try JSONSerialization.jsonObject(with: data)) else {
                status = .failed; return
            }
            providers = list; status = .ready
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }

    private func save(confirmed: Bool) async {
        guard current, scope.isCurrent(connection), status == .ready, !busy,
              confirmed ? attempted : !attempted,
              let body = original.assignment(provider: provider, model: model, effortSelection: effort,
                                             catalog: providers, profile: scope.profile, confirmed: confirmed) else { return }
        busy = true; attempted = true; problem = nil
        defer { busy = false }
        do {
            let (before, beforeResponse) = try await connection.signedRequest(
                path: CocoAuxiliaryTask.route, query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (beforeResponse as? HTTPURLResponse)?.statusCode == 200,
                  let live = CocoAuxiliaryTask.inventory(try JSONSerialization.jsonObject(with: before)),
                  live.first(where: { $0.id == original.id }) == original else {
                problem = "This task changed. Close and reopen Task models."; return
            }
            let (data, response) = try await connection.signedRequest(
                path: "api/model/set", method: "POST", json: body, query: scope.query,
                stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                problem = "Hermes did not confirm the change. Reopen Task models before trying again."; return
            }
            if !confirmed, receipt["ok"] as? Bool == false, receipt["confirm_required"] as? Bool == true,
               let warning = receipt["confirm_message"] as? String, !warning.isEmpty,
               receipt["scope"] as? String == "auxiliary",
               receipt["provider"] as? String == provider, receipt["model"] as? String == model {
                costWarning = String(warning.prefix(1000)); confirmCost = true; return
            }
            guard receipt["ok"] as? Bool == true, receipt["scope"] as? String == "auxiliary",
                  receipt["tasks"] as? [String] == [original.id],
                  receipt["provider"] as? String == provider, receipt["model"] as? String == model else {
                problem = "Hermes did not confirm the change. Reopen Task models before trying again."; return
            }
            let (after, afterResponse) = try await connection.signedRequest(
                path: CocoAuxiliaryTask.route, query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (afterResponse as? HTTPURLResponse)?.statusCode == 200,
                  let list = CocoAuxiliaryTask.inventory(try JSONSerialization.jsonObject(with: after)),
                  let saved = list.first(where: { $0.id == original.id }), saved.matches(body, prior: original) else {
                problem = "The host accepted the request, but readback did not confirm the requested assignment."; return
            }
            onResult("\(original.label) saved. Hermes hasn't run it with the new model yet.")
            dismiss()
        } catch { if scope.isCurrent(connection) { problem = "The result is unknown. Reopen Task models before trying again." } }
    }
}


// MARK: - Advanced model preferences

struct CocoAdvancedModelSnapshot: Equatable {
    let model: String
    let provider: String
    let configured: Int
    let automatic: Int
    let effective: Int
    let effort: String?
    let verbosity: String?
    let hasModelOverrides: Bool

    static let efforts = ["automatic", "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
    static let verbosities = ["automatic", "low", "medium", "high"]

    static func parse(info: Any, rawConfig: Any) -> Self? {
        guard let info = info as? [String: Any], let config = rawConfig as? [String: Any],
              let model = info["model"] as? String, !model.isEmpty, config["model"] as? String == model,
              let provider = info["provider"] as? String, !provider.isEmpty,
              let pin = info["config_context_length"] as? Int, pin >= 0,
              let auto = info["auto_context_length"] as? Int, auto >= 0,
              let effective = info["effective_context_length"] as? Int, effective >= 0,
              let rawPin = config["model_context_length"] as? Int, rawPin == pin else { return nil }
        let agent = config["agent"] as? [String: Any] ?? [:]
        let agentValid = config["agent"] == nil || config["agent"] is NSNull || config["agent"] is [String: Any]
        func selection(_ key: String, allowed: [String]) -> String? {
            guard agentValid else { return nil }
            guard let value = agent[key], !(value is NSNull) else { return "automatic" }
            guard let string = value as? String else { return nil }
            if string.isEmpty { return "automatic" }
            return allowed.contains(string) && string != "automatic" ? string : nil
        }
        let overrides = agent["reasoning_overrides"] as? [String: Any]
        return Self(model: model, provider: provider, configured: pin, automatic: auto, effective: effective,
                    effort: selection("reasoning_effort", allowed: efforts),
                    verbosity: selection("text_verbosity", allowed: verbosities),
                    hasModelOverrides: overrides.map { !$0.isEmpty } ?? (agent["reasoning_overrides"] != nil))
    }

    func sameConfiguration(as other: Self) -> Bool {
        model == other.model && provider == other.provider && configured == other.configured &&
        effort == other.effort && verbosity == other.verbosity && hasModelOverrides == other.hasModelOverrides
    }

    static func contextValue(_ text: String) -> Int? {
        if text.isEmpty { return 0 }
        guard text.range(of: "^[0-9]{1,9}$", options: .regularExpression) != nil,
              let value = Int(text), value == 0 || value >= 1_024 else { return nil }
        return value
    }

    func patch(context: Int, effort selectedEffort: String?, verbosity selectedVerbosity: String?) -> [String: Any]? {
        guard context == 0 || (1_024...999_999_999).contains(context),
              selectedEffort.map({ Self.efforts.contains($0) && effort != nil }) ?? (effort == nil),
              selectedVerbosity.map({ Self.verbosities.contains($0) && verbosity != nil }) ?? (verbosity == nil) else { return nil }
        var config: [String: Any] = [:]
        if context != configured {
            // A positive existing pin proves the on-disk model is a mapping.
            // Write its zero leaf explicitly: omitting a leaf during a deep merge
            // can otherwise restore the old context pin.
            if context == 0 { config["model"] = ["context_length": 0] }
            else { config["model_context_length"] = context }
        }
        var agent: [String: Any] = [:]
        if let selectedEffort, selectedEffort != effort {
            agent["reasoning_effort"] = selectedEffort == "automatic" ? NSNull() as Any : selectedEffort
        }
        if let selectedVerbosity, selectedVerbosity != verbosity {
            agent["text_verbosity"] = selectedVerbosity == "automatic" ? "" : selectedVerbosity
        }
        if !agent.isEmpty { config["agent"] = agent }
        return config.isEmpty ? nil : config
    }
}

private struct CocoAdvancedModelEditor: View {
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: CocoAdvancedModelSnapshot?
    @State private var context = ""
    @State private var effort = "automatic"
    @State private var verbosity = "automatic"
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var reload = UUID()
    @State private var busy = false
    @State private var attempted = false
    @State private var confirm = false
    @State private var notice: String?

    private var current: Bool {
        scope == CocoSettingsScope(connection) && scope.server.baseURL.scheme?.lowercased() == "https"
    }
    private var enabled: Bool { current && !busy && !attempted && status == .ready }
    private var patch: [String: Any]? {
        guard let snapshot, let value = CocoAdvancedModelSnapshot.contextValue(context) else { return nil }
        return snapshot.patch(context: value, effort: snapshot.effort == nil ? nil : effort,
                              verbosity: snapshot.verbosity == nil ? nil : verbosity)
    }

    private static let contextSizes = [32_768, 65_536, 131_072, 200_000, 262_144, 400_000, 1_000_000, 2_000_000]

    private static func size(_ value: Int) -> String {
        if value >= 1_000_000, value % 1_000_000 == 0 { return "\(value / 1_000_000)M" }
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value % 1_024 == 0 { return "\(value / 1_024)K" }
        return "\(Int((Double(value) / 1_000).rounded()))K"
    }

    private func contextOptions(_ snapshot: CocoAdvancedModelSnapshot) -> [(value: String, label: String)] {
        var sizes = Self.contextSizes
        if snapshot.configured > 0, !sizes.contains(snapshot.configured) { sizes.append(snapshot.configured) }
        if let typed = Int(context), typed > 0, !sizes.contains(typed) { sizes.append(typed) }
        let automatic = snapshot.automatic > 0 ? "Automatic (\(Self.size(snapshot.automatic)))" : "Automatic"
        return [(value: "", label: automatic)] + sizes.sorted().map { (value: String($0), label: Self.size($0)) }
    }

    private var contextSelection: Binding<String> {
        Binding(get: { context == "0" ? "" : context }, set: { context = $0 })
    }

    var body: some View {
        CocoSettingsPage(title: "Model preferences", onBack: { if !busy { dismiss() } }) {
            if let snapshot, current {
                CocoSettingsGroup(title: "Default model") {
                    CocoSettingsRow(icon: "cpu", artwork: BrandIcon.provider(snapshot.provider), title: snapshot.model, subtitle: snapshot.provider)
                }
                CocoSettingsGroup(title: "Memory") {
                    CocoSettingsPicker(title: "Context window", selection: contextSelection, options: contextOptions(snapshot))
                        .disabled(!enabled)
                }
                CocoSettingsNote("How much of a conversation the model can read at once. Automatic uses the size Hermes detects for this model. Choosing more than the model supports makes replies fail.")
                CocoSettingsGroup(title: "Replies") {
                    if snapshot.effort != nil {
                        CocoSettingsPicker(title: "Reasoning", selection: $effort,
                                           options: CocoAdvancedModelSnapshot.efforts.map { (value: $0, label: CocoReasoningLabel.text($0)) })
                            .disabled(!enabled)
                    } else {
                        CocoSettingsRow(title: "Reasoning", subtitle: "Set by hand on Hermes. Change it there.")
                    }
                    CocoSettingsDivider()
                    if snapshot.verbosity != nil {
                        CocoSettingsPicker(title: "Reply length", selection: $verbosity,
                                           options: CocoAdvancedModelSnapshot.verbosities.map {
                                               (value: $0, label: $0 == "automatic" ? "Model default" : $0 == "low" ? "Short" : $0 == "medium" ? "Medium" : "Long")
                                           })
                            .disabled(!enabled)
                    } else {
                        CocoSettingsRow(title: "Reply length", subtitle: "Set by hand on Hermes. Change it there.")
                    }
                }
                CocoSettingsNote("Reasoning is how long the model thinks before answering. Reply length works with OpenAI models that support it. Open conversations may keep their current settings.")
                if snapshot.hasModelOverrides { CocoSettingsNote("Some models in this profile have their own reasoning setting. Those stay as they are.") }
                CocoSettingsButton(title: "Save", busyTitle: "Saving…", busy: busy, enabled: enabled && patch != nil) { confirm = true }
            }
            if current, status == .empty {
                CocoSettingsNote("Choose a default model first. These preferences apply to it.")
            } else {
                CocoSettingsStatusView(status: current ? status : .disconnected, retry: { reload = UUID() })
            }
            if let notice { CocoSettingsNote(notice) }
            if !current { CocoSettingsNote("Changes need an HTTPS connection to the same Hermes profile. Close this page if the connection changed.") }
        }
        .interactiveDismissDisabled(busy)
        .onChange(of: current) { _, valid in
            if !valid { snapshot = nil; confirm = false }
        }
        .task(id: reload) { await load() }
        .confirmationDialog("Save model preferences?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Save") { Task { await save() } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Changes apply to \(scope.profile) and can affect which requests succeed, how fast replies are and what they cost.") }
    }

    private func read() async throws -> CocoAdvancedModelSnapshot? {
        let (info, infoResponse) = try await connection.signedRequest(path: "api/model/info", query: scope.query, stored: scope.server)
        guard scope.isCurrent(connection), (infoResponse as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: info) as? [String: Any],
           (object["model"] as? String)?.isEmpty ?? true {
            status = .empty; return nil
        }
        let (raw, rawResponse) = try await connection.signedRequest(path: "api/config",
            query: scope.query + [URLQueryItem(name: "include_defaults", value: "false")], stored: scope.server)
        guard scope.isCurrent(connection), (rawResponse as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        // Only allowlisted model preference fields survive this parse. Never retain or display the config payload.
        return try CocoAdvancedModelSnapshot.parse(info: JSONSerialization.jsonObject(with: info),
                                                   rawConfig: JSONSerialization.jsonObject(with: raw))
    }

    private func load() async {
        guard current, !busy, !attempted else { return }
        snapshot = nil; status = .loading
        do {
            let value = try await read()
            guard scope.isCurrent(connection) else { return }
            guard let value else { if status != .empty { status = .failed }; return }
            apply(value)
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }

    private func apply(_ value: CocoAdvancedModelSnapshot) {
        snapshot = value; context = value.configured == 0 ? "" : String(value.configured)
        effort = value.effort ?? "automatic"; verbosity = value.verbosity ?? "automatic"; status = .ready
    }

    private func save() async {
        guard enabled, scope.isCurrent(connection), let original = snapshot, let patch,
              let wantedContext = CocoAdvancedModelSnapshot.contextValue(context) else { return }
        let wantedEffort = original.effort == nil ? nil : effort
        let wantedVerbosity = original.verbosity == nil ? nil : verbosity
        busy = true; attempted = true; notice = nil
        defer { busy = false }
        do {
            guard let before = try await read(), scope.isCurrent(connection),
                  before.sameConfiguration(as: original) else {
                if scope.isCurrent(connection) { notice = "The model configuration changed. Close and reopen this page." }
                return
            }
            let (data, response) = try await connection.signedRequest(path: "api/config", method: "PUT",
                json: ["config": patch, "profile": scope.profile], query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any], receipt["ok"] as? Bool == true,
                  let after = try await read(), scope.isCurrent(connection),
                  after.model == original.model, after.provider == original.provider,
                  after.configured == wantedContext, after.effort == wantedEffort, after.verbosity == wantedVerbosity else {
                if scope.isCurrent(connection) { notice = "Hermes couldn't confirm the change. Reopen this page before trying again." }
                return
            }
            apply(after)
            attempted = false
            notice = "Saved. Hermes confirmed the new preferences; it hasn't replied with them yet."
        } catch { if scope.isCurrent(connection) { notice = "The result is unknown. Reopen this page before trying again." } }
    }
}

// MARK: - Mixture of Agents

struct CocoMoaSlot: Codable, Equatable {
    var provider: String
    var model: String
    var reasoningEffort: String?
    var enabled: Bool?
    enum CodingKeys: String, CodingKey {
        case provider, model, enabled
        case reasoningEffort = "reasoning_effort"
    }

    var complete: Bool {
        CocoCustomEndpoint.validText(provider, limit: 128) && provider.lowercased() != "moa" &&
        CocoCustomEndpoint.validText(model, limit: 256)
    }

    func allowed(in catalog: [CocoAuxiliaryProvider], original: Self?) -> Bool {
        guard complete else { return false }
        if provider == original?.provider && model == original?.model { return true }
        return catalog.contains(where: { $0.id == provider && $0.models.contains(model) })
    }
}

struct CocoMoaPreset: Codable, Equatable {
    var enabled: Bool
    var referenceModels: [CocoMoaSlot]
    var aggregator: CocoMoaSlot
    var referenceTemperature: Double?
    var aggregatorTemperature: Double?
    var referenceTimeout: Double?
    var degradedReferencePolicy: String
    var fanout: String
    enum CodingKeys: String, CodingKey {
        case enabled, aggregator, fanout
        case referenceModels = "reference_models"
        case referenceTemperature = "reference_temperature"
        case aggregatorTemperature = "aggregator_temperature"
        case referenceTimeout = "reference_timeout"
        case degradedReferencePolicy = "degraded_reference_policy"
    }

    var complete: Bool {
        !referenceModels.isEmpty && referenceModels.allSatisfy { $0.complete && $0.enabled != nil } &&
        aggregator.complete && ["loud", "silent"].contains(degradedReferencePolicy) &&
        (fanout == "user_turn" || fanout == "per_iteration" ||
         (fanout.hasPrefix("every_n:") && (Int(fanout.dropFirst(8)) ?? 0) >= 2))
    }

    static func temperature(_ value: String) -> Double? {
        guard let number = Double(value.replacingOccurrences(of: ",", with: ".")), number.isFinite,
              (0...2).contains(number) else { return nil }
        return number
    }

    func allowed(in catalog: [CocoAuxiliaryProvider], original: Self) -> Bool {
        guard complete, !enabled || referenceModels.contains(where: { $0.enabled == true }),
              aggregator.allowed(in: catalog, original: original.aggregator) else { return false }
        // A retained route is safe to preserve even if absent from today's picker.
        // Any newly selected route must come from the scoped catalog.
        return referenceModels.allSatisfy { slot in
            slot.allowed(in: catalog, original: original.referenceModels.first {
                $0.provider == slot.provider && $0.model == slot.model
            })
        }
    }
}

struct CocoMoaSnapshot: Codable, Equatable {
    var defaultPreset: String
    var activePreset: String
    var presets: [String: CocoMoaPreset]
    var privacyFilter: String?
    enum CodingKeys: String, CodingKey {
        case defaultPreset = "default_preset"
        case activePreset = "active_preset"
        case presets
        case privacyFilter = "privacy_filter"
    }

    static func parse(_ data: Data) -> Self? {
        guard let value = try? JSONDecoder().decode(Self.self, from: data),
              !value.presets.isEmpty, value.presets[value.defaultPreset] != nil,
              value.activePreset.isEmpty || value.presets[value.activePreset] != nil,
              value.presets.allSatisfy({ !$0.key.isEmpty && $0.value.complete }) else { return nil }
        return value
    }

    func replacing(_ name: String, with preset: CocoMoaPreset, catalog: [CocoAuxiliaryProvider]) -> Self? {
        guard let original = presets[name], preset.allowed(in: catalog, original: original) else { return nil }
        var copy = self
        copy.presets[name] = preset
        return copy
    }

    func payload(profile: String) throws -> [String: Any] {
        let data = try JSONEncoder().encode(self)
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderInvalidValue)
        }
        // Host preserves privacy_filter separately; never change it from this editor.
        object.removeValue(forKey: "privacy_filter")
        object["profile"] = profile
        return object
    }
}

private struct CocoMoaSettingsPage: View {
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: CocoMoaSnapshot?
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var reload = UUID()
    @State private var selection: Selection?
    @State private var notice: String?
    private struct Selection: Identifiable {
        let id: String
        let snapshot: CocoMoaSnapshot
    }
    private var current: Bool { scope == CocoSettingsScope(connection) }

    var body: some View {
        CocoSettingsPage(title: "Mixture of Agents", onBack: { dismiss() }) {
            CocoSettingsNote("Several advisor models answer first, then a final model combines their ideas into one reply. This costs more and sends your conversation to each provider.")
            if let snapshot, current {
                let secure = scope.server.baseURL.scheme?.lowercased() == "https"
                let names = snapshot.presets.keys.sorted()
                CocoSettingsGroup(title: "Presets") {
                    ForEach(names, id: \.self) { name in
                        if name != names.first { CocoSettingsDivider(leading: 62) }
                        if let preset = snapshot.presets[name] {
                            CocoSettingsRow(icon: "square.stack.3d.up", title: name,
                                            subtitle: (preset.referenceModels.count == 1 ? "1 advisor" : "\(preset.referenceModels.count) advisors")
                                                + (preset.enabled ? "" : " · Off"),
                                            trailing: snapshot.activePreset == name ? "In use" : snapshot.defaultPreset == name ? "Default" : nil,
                                            action: secure ? { selection = Selection(id: name, snapshot: snapshot) } : nil)
                        }
                    }
                }
                CocoSettingsNote(secure
                    ? "Editing a preset doesn't switch to it. Adding or deleting presets isn't available in Coco yet."
                    : "Connect to Hermes over HTTPS to edit presets.")
            }
            CocoSettingsStatusView(status: current ? status : .disconnected, retry: { reload = UUID() })
            if let notice { CocoSettingsNote(notice) }
        }
        .sheet(item: $selection, onDismiss: { reload = UUID() }) { request in
            if let preset = request.snapshot.presets[request.id] {
                CocoMoaPresetEditor(scope: scope, name: request.id, original: request.snapshot, preset: preset) { notice = $0 }
            }
        }
        .task(id: reload) { await load() }
        .onChange(of: current) { _, valid in if !valid { snapshot = nil; notice = nil } }
    }

    private func load() async {
        snapshot = nil; status = .loading
        guard current, scope.isCurrent(connection) else { return }
        do {
            let (data, response) = try await connection.signedRequest(path: "api/model/moa", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            guard let value = CocoMoaSnapshot.parse(data) else { status = .failed; return }
            snapshot = value; status = .ready
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }
}

private struct CocoMoaSlotFields: View {
    @Binding var slot: CocoMoaSlot
    let catalog: [CocoAuxiliaryProvider]
    var reference = false

    private var models: [String] { catalog.first(where: { $0.id == slot.provider })?.models ?? [] }
    private var providerOptions: [(value: String, label: String)] {
        var options: [(value: String, label: String)] = []
        if !catalog.contains(where: { $0.id == slot.provider }) {
            options.append((value: slot.provider, label: slot.provider.isEmpty ? "Choose a provider" : slot.provider))
        }
        return options + catalog.map { (value: $0.id, label: $0.name) }
    }
    private var modelOptions: [(value: String, label: String)] {
        var options: [(value: String, label: String)] = []
        if !models.contains(slot.model) {
            options.append((value: slot.model, label: slot.model.isEmpty ? "Choose a model" : slot.model))
        }
        return options + models.map { (value: $0, label: $0) }
    }
    private var effortOptions: [(value: String, label: String)] {
        var options: [(value: String, label: String)] = []
        if let value = slot.reasoningEffort, !CocoAdvancedModelSnapshot.efforts.contains(value) {
            options.append((value: value, label: CocoReasoningLabel.text(value)))
        }
        return options + CocoAdvancedModelSnapshot.efforts.map { (value: $0, label: CocoReasoningLabel.text($0)) }
    }

    var body: some View {
        if reference {
            CocoSettingsToggle(title: "Use this advisor", isOn: Binding(get: { slot.enabled ?? true }, set: { slot.enabled = $0 }))
            CocoSettingsDivider()
        }
        CocoSettingsPicker(title: "Provider", selection: $slot.provider, options: providerOptions)
        CocoSettingsDivider()
        CocoSettingsPicker(title: "Model", selection: $slot.model, options: modelOptions)
        CocoSettingsDivider()
        CocoSettingsPicker(title: "Reasoning", selection: Binding(
            get: { slot.reasoningEffort ?? "automatic" },
            set: { slot.reasoningEffort = $0 == "automatic" ? nil : $0 }
        ), options: effortOptions)
        // Selection changes deliberately leave the old model visible as an
        // unavailable value until the user chooses a valid replacement.
    }
}

private struct CocoMoaPresetEditor: View {
    let scope: CocoSettingsScope
    let name: String
    let original: CocoMoaSnapshot
    var onResult: (String) -> Void = { _ in }
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var draft: CocoMoaPreset
    @State private var referenceTemperature: String
    @State private var aggregatorTemperature: String
    @State private var catalog: [CocoAuxiliaryProvider] = []
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var reload = UUID()
    @State private var busy = false
    @State private var attempted = false
    @State private var confirm = false
    @State private var problem: String?

    init(scope: CocoSettingsScope, name: String, original: CocoMoaSnapshot, preset: CocoMoaPreset,
         onResult: @escaping (String) -> Void = { _ in }) {
        self.scope = scope; self.name = name; self.original = original; self.onResult = onResult
        _draft = State(initialValue: preset)
        _referenceTemperature = State(initialValue: preset.referenceTemperature.map { String($0) } ?? "")
        _aggregatorTemperature = State(initialValue: preset.aggregatorTemperature.map { String($0) } ?? "")
    }

    private var current: Bool { scope == CocoSettingsScope(connection) && scope.server.baseURL.scheme?.lowercased() == "https" }
    private var enabled: Bool { current && status == .ready && !busy && !attempted }
    private var proposed: CocoMoaSnapshot? {
        var next = draft
        let ref = CocoMoaPreset.temperature(referenceTemperature)
        let agg = CocoMoaPreset.temperature(aggregatorTemperature)
        guard referenceTemperature.isEmpty || ref != nil,
              aggregatorTemperature.isEmpty || agg != nil else { return nil }
        next.referenceTemperature = ref; next.aggregatorTemperature = agg
        guard let value = original.replacing(name, with: next, catalog: catalog), value != original else { return nil }
        return value
    }

    private static let temperatures: [Double] = [0, 0.2, 0.4, 0.6, 0.7, 0.8, 1, 1.2, 1.5, 2]

    private func temperatureOptions(_ currentValue: String) -> [(value: String, label: String)] {
        var values = Self.temperatures.map { String($0) }
        if !currentValue.isEmpty, !values.contains(currentValue) { values.append(currentValue) }
        let numbers = values.compactMap { value in Double(value).map { (value, $0) } }.sorted { $0.1 < $1.1 }
        return [(value: "", label: "Provider default")] + numbers.map { pair in
            (value: pair.0, label: pair.1.formatted(.number.precision(.fractionLength(0...2)))
                + (pair.1 == 0 ? " (most focused)" : pair.1 >= 1.5 ? " (most varied)" : ""))
        }
    }

    private var fanoutOptions: [(value: String, label: String)] {
        var options: [(value: String, label: String)] = [
            (value: "user_turn", label: "Once per message"),
            (value: "per_iteration", label: "Every step"),
            (value: "every_n:2", label: "Every 2 steps"),
            (value: "every_n:3", label: "Every 3 steps"),
            (value: "every_n:5", label: "Every 5 steps")]
        if !options.contains(where: { $0.value == draft.fanout }) {
            options.append((value: draft.fanout, label: draft.fanout.hasPrefix("every_n:")
                ? "Every " + String(draft.fanout.dropFirst(8)) + " steps" : draft.fanout))
        }
        return options
    }

    /// Bounds-checked so removing an advisor can't leave a stale index binding.
    private func reference(_ index: Int) -> Binding<CocoMoaSlot> {
        Binding(get: {
            draft.referenceModels.indices.contains(index) ? draft.referenceModels[index]
                : CocoMoaSlot(provider: "", model: "", reasoningEffort: nil, enabled: true)
        }, set: { value in
            if draft.referenceModels.indices.contains(index) { draft.referenceModels[index] = value }
        })
    }

    var body: some View {
        CocoSettingsPage(title: name, onBack: { if !busy { dismiss() } }) {
            CocoSettingsGroup {
                CocoSettingsToggle(icon: "square.stack.3d.up", title: "Preset on", subtitle: "When off, Hermes won't run this preset.",
                                   isOn: $draft.enabled)
            }.disabled(!enabled)
            ForEach(draft.referenceModels.indices, id: \.self) { index in
                CocoSettingsGroup(title: "Advisor \(index + 1)") {
                    CocoMoaSlotFields(slot: reference(index), catalog: catalog, reference: true)
                    if draft.referenceModels.count > 1 {
                        CocoSettingsDivider()
                        CocoSettingsRow(title: "Remove advisor", destructive: true,
                                        action: enabled ? {
                                            if draft.referenceModels.indices.contains(index) { draft.referenceModels.remove(at: index) }
                                        } : nil)
                    }
                }.disabled(!enabled)
            }
            CocoSettingsGroup {
                CocoSettingsRow(icon: "plus", title: "Add advisor",
                                action: enabled && draft.referenceModels.count < 12 ? {
                                    draft.referenceModels.append(CocoMoaSlot(provider: "", model: "", reasoningEffort: nil, enabled: true))
                                } : nil)
            }
            CocoSettingsGroup(title: "Final model") {
                CocoMoaSlotFields(slot: $draft.aggregator, catalog: catalog)
            }.disabled(!enabled)
            CocoSettingsNote("The final model reads the advisors' answers and writes the reply.")
            CocoSettingsGroup(title: "Behaviour") {
                CocoSettingsPicker(title: "Advisor creativity", selection: $referenceTemperature,
                                   options: temperatureOptions(referenceTemperature))
                CocoSettingsDivider()
                CocoSettingsPicker(title: "Final model creativity", selection: $aggregatorTemperature,
                                   options: temperatureOptions(aggregatorTemperature))
                CocoSettingsDivider()
                CocoSettingsPicker(title: "Ask advisors", selection: $draft.fanout, options: fanoutOptions)
            }.disabled(!enabled)
            CocoSettingsNote("Lower creativity gives steadier answers. Asking advisors more often follows long tasks more closely but costs more. New models must come from this profile's providers; models already in the preset can stay.")
            CocoSettingsStatusView(status: current ? status : .disconnected, retry: { reload = UUID() })
            CocoSettingsButton(title: "Save", busyTitle: "Saving…", busy: busy, enabled: enabled && proposed != nil) { confirm = true }
            if let problem { CocoSettingsNote(problem) }
            if !current { CocoSettingsNote("Changes need an HTTPS connection to the same Hermes profile. Close this page if the connection changed.") }
        }
        .interactiveDismissDisabled(busy)
        .onChange(of: current) { _, valid in if !valid { confirm = false; catalog = [] } }
        .task(id: reload) { await loadCatalog() }
        .confirmationDialog("Save this preset?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Save") { Task { await save() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This changes \(name) in \(scope.profile). Each reply calls several models, which costs more and shares your conversation with each provider. Other presets stay as they are.")
        }
    }

    private func loadCatalog() async {
        guard current, !busy, !attempted else { return }
        status = .loading
        do {
            let (data, response) = try await connection.signedRequest(path: "api/model/options",
                query: scope.query + [URLQueryItem(name: "explicit_only", value: "true")], stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard let http = response as? HTTPURLResponse else { status = .failed; return }
            guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return }
            guard let rows = CocoAuxiliaryProvider.inventory(try JSONSerialization.jsonObject(with: data)) else { status = .failed; return }
            catalog = rows; status = .ready
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }

    private func save() async {
        guard enabled, scope.isCurrent(connection), let desired = proposed else { return }
        busy = true; attempted = true; problem = nil
        defer { busy = false }
        do {
            let (before, beforeResponse) = try await connection.signedRequest(path: "api/model/moa", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (beforeResponse as? HTTPURLResponse)?.statusCode == 200, CocoMoaSnapshot.parse(before) == original else {
                problem = "Presets changed. Close and reopen Mixture of Agents."; return
            }
            let (data, response) = try await connection.signedRequest(path: "api/model/moa", method: "PUT",
                json: desired.payload(profile: scope.profile), query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, CocoMoaSnapshot.parse(data) == desired else {
                problem = "Hermes did not confirm the change. Reopen Mixture of Agents before trying again."; return
            }
            let (after, afterResponse) = try await connection.signedRequest(path: "api/model/moa", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (afterResponse as? HTTPURLResponse)?.statusCode == 200, CocoMoaSnapshot.parse(after) == desired else {
                problem = "Hermes accepted the change, but the saved presets didn't match. Reopen Mixture of Agents to check."; return
            }
            onResult("\(name) saved.")
            dismiss()
        } catch { if scope.isCurrent(connection) { problem = "The result is unknown. Reopen this page before trying again." } }
    }
}


// MARK: - External provider accounts

struct CocoCLIAccount: Identifiable, Equatable {
    let id: String
    let label: String
    let state: String
    let canSignIn: Bool
    let resetAt: Date?

    static func inventory(_ object: Any, provider: String) -> [Self]? {
        guard let object = object as? [String: Any], object["provider"] as? String == provider,
              let rows = object["accounts"] as? [[String: Any]] else { return nil }
        var result: [Self] = []
        for row in rows {
            guard let id = row["id"] as? String, CocoOAuthAccount.safeIdentifier(id),
                  id != "primary", id != "new",
                  let label = row["label"] as? String,
                  let state = row["state"] as? String,
                  ["active", "ready", "signed_out", "rate_limited"].contains(state),
                  let canSignIn = row["can_sign_in"] as? Bool,
                  !result.contains(where: { $0.id == id }) else { return nil }
            let resetAt = (row["reset_at"] as? Double).flatMap {
                $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil
            }
            result.append(Self(id: id, label: String(label.prefix(150)), state: state,
                               canSignIn: canSignIn, resetAt: resetAt))
        }
        return result
    }

    var statusLabel: String {
        switch state {
        case "active": "Active"
        case "ready": "Ready"
        case "signed_out": "Signed out"
        case "rate_limited": "Rate limited"
        default: "Unknown"
        }
    }

    static func allowsStart(target: String, provider: CocoOAuthAccount, rows: [Self]) -> Bool {
        guard provider.flow == "external", provider.cliLogin, !provider.cliMissing,
              !provider.inherited, !provider.environmentKey else { return false }
        if target == "primary" { return true }
        guard provider.cliAccounts else { return false }
        if target == "new" { return true }
        return rows.contains { $0.id == target && $0.canSignIn }
    }
}

struct CocoCLILoginSession: Equatable {
    let id: String
    let target: String
    let expiresAt: Date
    let interval: Int

    static func parse(_ object: [String: Any], target: String, now: Date = Date()) -> Self? {
        guard let id = object["session_id"] as? String, CocoOAuthAccount.safeIdentifier(id),
              object["flow"] as? String == "cli_login", object["account"] as? String == target,
              let expiry = object["expires_in"] as? Int, (1...3600).contains(expiry),
              let interval = object["poll_interval"] as? Int, (1...60).contains(interval) else { return nil }
        return Self(id: id, target: target, expiresAt: now.addingTimeInterval(TimeInterval(expiry)),
                    interval: max(2, interval))
    }

    static func authorizationURL(_ object: [String: Any]) -> URL? {
        // The CLI's callback URL may refer to a loopback listener on the host.
        // On a remote phone, use only its printed HTTPS authorization URL.
        guard let url = CocoOAuthSession.authorizationURL(object["auth_url"] as? String),
              let host = url.host?.lowercased(), host != "localhost",
              host != "127.0.0.1", host != "::1", host != "[::1]" else { return nil }
        return url
    }

    func matchesPoll(_ object: [String: Any]) -> Bool {
        object["session_id"] as? String == id && object["account"] as? String == target
    }
}

private struct CocoCLIAccountSettings: View {
    let account: CocoOAuthAccount
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var live: CocoOAuthAccount?
    @State private var rows: [CocoCLIAccount] = []
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var reload = UUID()
    @State private var pollID = UUID()
    @State private var session: CocoCLILoginSession?
    @State private var beforeIDs: Set<String> = []
    @State private var authorizationURL: URL?
    @State private var code = ""
    @State private var busy = false
    @State private var checking = false
    @State private var uncertain = false
    @State private var notice: String?
    @State private var pendingStart: String?
    @State private var pendingRemove: CocoCLIAccount?
    @State private var confirmStart = false
    @State private var confirmRemove = false
    @State private var confirmLeave = false

    private var current: Bool { scope == CocoSettingsScope(connection) }
    private var writable: Bool { current && scope.server.baseURL.scheme?.lowercased() == "https" }
    private var route: String { "api/providers/oauth/" + account.id }
    private var idle: Bool { writable && !busy && session == nil && !uncertain && status == .ready }
    private var validCode: Bool {
        !code.isEmpty && code.count <= 16_384 && code == code.trimmingCharacters(in: .whitespacesAndNewlines) &&
        code.rangeOfCharacter(from: .controlCharacters) == nil
    }
    private var owned: Bool {
        guard let live else { return false }
        return live.cliLogin && live.flow == "external" && !live.inherited && !live.environmentKey
    }

    var body: some View {
        CocoSettingsPage(title: account.name, onBack: {
            guard !busy else { return }
            if session != nil { confirmLeave = true } else { dismiss() }
        }) {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "person.badge.key", artwork: BrandIcon.provider(account.id, account.name), title: account.name,
                                subtitle: scope.profile + " profile",
                                trailing: current ? live?.state ?? "Checking…" : "Not connected")
            }
            if current {
                if let session {
                    sessionContent(session)
                } else if let live, status == .ready {
                    if live.cliMissing {
                        CocoSettingsNote("The program this provider needs isn't installed on the computer running Hermes. Install it there, then sign in.")
                    } else if !owned {
                        CocoSettingsNote("This sign-in comes from the default profile or an API key, so it can't be changed here.")
                    }
                    if owned {
                        CocoSettingsGroup(title: "Main account") {
                            CocoSettingsRow(icon: "person.crop.circle", title: live.cliVerified == true ? "Sign in again" : "Sign in",
                                            action: idle && CocoCLIAccount.allowsStart(target: "primary", provider: live, rows: rows) ?
                                                { askStart("primary") } : nil)
                        }
                    }
                    if live.cliAccounts {
                        CocoSettingsGroup(title: "Provider accounts") {
                            if rows.isEmpty { CocoSettingsRow(title: "No extra accounts yet") }
                            ForEach(rows) { row in
                                if row.id != rows.first?.id || rows.isEmpty { CocoSettingsDivider() }
                                CocoSettingsRow(icon: "person.crop.circle", title: row.label.isEmpty ? "Account" : row.label,
                                                subtitle: row.resetAt.map { "Limit resets " + $0.formatted(date: .abbreviated, time: .shortened) },
                                                trailing: row.statusLabel)
                                if owned {
                                    if row.canSignIn && !live.cliMissing {
                                        CocoSettingsDivider(leading: 62)
                                        CocoSettingsRow(title: "Sign in again", action: idle ? { askStart(row.id) } : nil)
                                    }
                                    CocoSettingsDivider(leading: 62)
                                    CocoSettingsRow(title: "Remove account", destructive: true,
                                                    action: idle ? { pendingRemove = row; confirmRemove = true } : nil)
                                }
                            }
                            CocoSettingsDivider()
                            CocoSettingsRow(icon: "plus", title: "Add account",
                                            action: idle && CocoCLIAccount.allowsStart(target: "new", provider: live, rows: rows) ?
                                                { askStart("new") } : nil)
                        }
                        CocoSettingsNote("Hermes switches between these accounts on its own. An account showing Active or Ready can still fail a request.")
                    }
                }
                CocoSettingsStatusView(status: status, retry: { if !busy && session == nil { reload = UUID() } })
                if !writable { CocoSettingsNote("Connect to Hermes over HTTPS to change these accounts.") }
            } else {
                CocoSettingsNote("The profile or connection changed. A sign-in already started may still finish or expire.")
            }
            if busy { CocoSettingsWorking() }
            if let notice { CocoSettingsNote(notice) }
        }
        .interactiveDismissDisabled(busy || session != nil)
        .task(id: reload) { await refresh() }
        .task(id: pollID) { await poll() }
        .onChange(of: current) { _, valid in
            if !valid {
                code = ""; authorizationURL = nil; rows = []; live = nil
                confirmStart = false; confirmRemove = false; pollID = UUID()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, session != nil, current { pollID = UUID() }
        }
        .onDisappear { code = ""; authorizationURL = nil }
        .confirmationDialog("Start provider sign-in?", isPresented: $confirmStart, titleVisibility: .visible) {
            Button("Continue") { if let target = pendingStart { Task { await begin(target) } } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes will run the provider's own declared sign-in on the host for \(scope.profile). Coco will not execute a command entered by you.")
        }
        .confirmationDialog("Remove this account?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove account", role: .destructive) {
                if let row = pendingRemove { Task { await remove(row) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the selected credential from the provider's pool and may delete its managed sign-in folder on Hermes. It may affect active model requests. Other accounts are not selected.")
        }
        .confirmationDialog("Leave sign-in?", isPresented: $confirmLeave, titleVisibility: .visible) {
            if writable, let session {
                Button("Cancel sign-in", role: .destructive) { Task { await cancel(session) } }
            }
            Button("Close without confirmed cancellation", role: .destructive) { dismiss() }
            Button("Keep open", role: .cancel) {}
        } message: { Text("Closing this page alone does not stop the provider's sign-in on Hermes.") }
    }

    private func askStart(_ target: String) {
        pendingStart = target; confirmStart = true
    }

    @ViewBuilder private func sessionContent(_ session: CocoCLILoginSession) -> some View {
        CocoSettingsGroup(title: "Complete sign-in") {
            if let url = authorizationURL {
                CocoSettingsRow(icon: "safari", title: "Open sign-in page", subtitle: url.host,
                                action: writable && !busy && Date() < session.expiresAt ? { openURL(url) } : nil)
            } else {
                CocoSettingsRow(icon: "hourglass", title: "Waiting for a secure sign-in link")
            }
        }
        CocoSettingsNote("Open only the provider you meant to connect. If the website shows a code or a return address, paste it below.")
        CocoSettingsGroup(title: "If the website shows a code") {
            CocoSettingsField(placeholder: "Code or full return address", text: $code, secure: true)
                .disabled(busy || !writable)
        }
        CocoSettingsButton(title: "Submit code", busyTitle: "Submitting…", busy: busy,
                           enabled: writable && validCode && Date() < session.expiresAt) {
            let value = code; code = ""
            Task { await submit(value, session: session) }
        }
        if checking { CocoSettingsWorking("Waiting for you to finish signing in…") }
        CocoSettingsGroup {
            CocoSettingsRow(title: "Check status", action: current && !busy ? { pollID = UUID() } : nil)
            CocoSettingsDivider()
            CocoSettingsRow(title: "Cancel sign-in", destructive: true,
                            action: writable && !busy ? { Task { await cancel(session) } } : nil)
        }
    }

    private func read() async throws -> (CocoOAuthAccount, [CocoCLIAccount])? {
        let (data, response) = try await connection.signedRequest(path: "api/providers/oauth", query: scope.query, stored: scope.server)
        guard scope.isCurrent(connection) else { return nil }
        guard let http = response as? HTTPURLResponse else { status = .failed; return nil }
        guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return nil }
        guard let provider = CocoOAuthAccount.inventory(from: try JSONSerialization.jsonObject(with: data))?
            .first(where: { $0.id == account.id && $0.cliLogin && $0.flow == "external" }) else { status = .unsupported; return nil }
        if !provider.cliAccounts { return (provider, []) }
        let (pool, poolResponse) = try await connection.signedRequest(path: route + "/accounts", query: scope.query, stored: scope.server)
        guard scope.isCurrent(connection) else { return nil }
        guard let poolHTTP = poolResponse as? HTTPURLResponse else { status = .failed; return nil }
        guard poolHTTP.statusCode == 200 else { status = .failure(httpStatus: poolHTTP.statusCode); return nil }
        guard let accounts = CocoCLIAccount.inventory(try JSONSerialization.jsonObject(with: pool), provider: account.id) else {
            status = .failed; return nil
        }
        return (provider, accounts)
    }

    private func refresh() async {
        guard current else { return }
        status = .loading; live = nil; rows = []
        do {
            guard let (provider, accounts) = try await read(), scope.isCurrent(connection) else { return }
            live = provider; rows = accounts; status = .ready
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }

    private func begin(_ target: String) async {
        guard idle, scope.isCurrent(connection), let live,
              CocoCLIAccount.allowsStart(target: target, provider: live, rows: rows) else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            guard let (provider, fresh) = try await read(), scope.isCurrent(connection),
                  CocoCLIAccount.allowsStart(target: target, provider: provider, rows: fresh) else {
                if scope.isCurrent(connection) { notice = "Provider availability changed. Reopen this page." }
                return
            }
            beforeIDs = Set(fresh.map(\.id))
            let (data, response) = try await connection.signedRequest(path: route + "/start", method: "POST",
                json: ["account": target], query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                uncertain = true; notice = "Sign-in start is unconfirmed. Check the original profile before retrying."; return
            }
            guard let started = CocoCLILoginSession.parse(object, target: target) else {
                if let id = object["session_id"] as? String, CocoOAuthAccount.safeIdentifier(id) {
                    session = CocoCLILoginSession(id: id, target: target, expiresAt: Date(), interval: 5)
                }
                uncertain = true; notice = "Hermes returned an unsupported session. Cancel it if possible."; return
            }
            authorizationURL = nil; session = started; pollID = UUID()
        } catch { if scope.isCurrent(connection) { uncertain = true; notice = "Sign-in start is unconfirmed. Check the original profile before retrying." } }
    }

    private func poll() async {
        guard let session, current else { return }
        checking = true
        defer { if self.session?.id == session.id { checking = false } }
        var failures = 0
        while !Task.isCancelled, scope.isCurrent(connection), self.session?.id == session.id {
            if busy {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                continue
            }
            do {
                let (data, response) = try await connection.signedRequest(path: route + "/poll/" + session.id,
                    query: scope.query, stored: scope.server)
                guard scope.isCurrent(connection), self.session?.id == session.id else { return }
                if busy { continue }
                if (response as? HTTPURLResponse)?.statusCode == 404 {
                    await finish(session, approved: false, message: "The sign-in session is no longer available."); return
                }
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      session.matchesPoll(object), let state = object["status"] as? String else {
                    notice = "Could not verify sign-in status. Check again or cancel."; return
                }
                failures = 0
                authorizationURL = CocoCLILoginSession.authorizationURL(object)
                switch state {
                case "approved": await finish(session, approved: true); return
                case "pending": break
                case "error", "denied", "expired", "cancelled":
                    await finish(session, approved: false, message: "Sign-in did not complete. Check the account inventory."); return
                default: notice = "Hermes returned an unknown sign-in status."; return
                }
            } catch {
                guard scope.isCurrent(connection), self.session?.id == session.id else { return }
                failures += 1
                if failures >= 3 { notice = "Connection interrupted. Check status again or cancel."; return }
            }
            if Date() >= session.expiresAt { notice = "Sign-in window ended. Check status or cancel."; return }
            do { try await Task.sleep(for: .seconds(session.interval)) } catch { return }
        }
    }

    private func finish(_ session: CocoCLILoginSession, approved: Bool, message: String? = nil) async {
        guard scope.isCurrent(connection), self.session?.id == session.id else { return }
        busy = true
        defer { busy = false }
        self.session = nil; code = ""; authorizationURL = nil; checking = false
        await refresh()
        guard scope.isCurrent(connection) else { return }
        if approved {
            let verified: Bool
            if session.target == "primary" { verified = live?.cliVerified == true }
            else if session.target == "new" {
                let added = rows.filter { !beforeIDs.contains($0.id) && $0.canSignIn && $0.state != "signed_out" }
                verified = added.count == 1
            }
            else { verified = rows.contains { $0.id == session.target && $0.state != "signed_out" } }
            if verified && status == .ready {
                notice = session.target == "new" ?
                    "Hermes reports completed sign-in and a new pooled account. The session does not identify the exact new row." :
                    "Hermes reports completed sign-in and updated account status."
            } else {
                notice = "Sign-in completed, but account status could not be verified. Check the inventory before retrying."
            }
            uncertain = !verified || status != .ready
        } else { notice = message; uncertain = true }
    }

    private func submit(_ value: String, session: CocoCLILoginSession) async {
        guard writable, !busy, self.session?.id == session.id, Date() < session.expiresAt else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            let (data, response) = try await connection.signedRequest(path: route + "/submit", method: "POST",
                json: ["session_id": session.id, "code": value], query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection), self.session?.id == session.id else { return }
            if (response as? HTTPURLResponse)?.statusCode == 200,
               let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               receipt["ok"] as? Bool == true, receipt["status"] as? String == "pending" {
                notice = "Authorization submitted. Waiting for the provider's result."
            } else { notice = "Submission was not confirmed. Check status before trying again." }
            pollID = UUID()
        } catch { if scope.isCurrent(connection) { notice = "Submission outcome is unconfirmed."; pollID = UUID() } }
    }

    private func cancel(_ session: CocoCLILoginSession) async {
        guard writable, !busy, self.session?.id == session.id else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            let (data, response) = try await connection.signedRequest(path: "api/providers/oauth/sessions/" + session.id,
                method: "DELETE", query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection), self.session?.id == session.id else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, receipt["session_id"] as? String == session.id else {
                notice = "Cancellation is unconfirmed. Check status."; return
            }
            await finish(session, approved: false, message: "Hermes accepted cancellation. Sign-in may have completed before cancellation.")
        } catch { if scope.isCurrent(connection) { notice = "Cancellation is unconfirmed. Check status or retry cancellation." } }
    }

    private func remove(_ row: CocoCLIAccount) async {
        guard idle, owned, scope.isCurrent(connection), rows.contains(row) else { return }
        busy = true; notice = nil
        defer { busy = false }
        do {
            guard let (provider, fresh) = try await read(), scope.isCurrent(connection),
                  provider.cliAccounts, !provider.inherited, !provider.environmentKey,
                  fresh.contains(row) else {
                if scope.isCurrent(connection) { notice = "Account status changed. Reopen this page." }
                return
            }
            let (data, response) = try await connection.signedRequest(path: route + "/accounts/" + row.id,
                method: "DELETE", query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true, receipt["provider"] as? String == account.id else {
                uncertain = true; notice = "Removal was not confirmed. Reopen the account inventory."; return
            }
            await refresh()
            guard scope.isCurrent(connection) else { return }
            let removed = status == .ready && !rows.contains(where: { $0.id == row.id })
            notice = removed ? "Account removal confirmed." : "Removal readback could not be verified. Reopen the account inventory."
            uncertain = !removed
        } catch { if scope.isCurrent(connection) { uncertain = true; notice = "Removal outcome is unconfirmed. Reopen the account inventory." } }
    }
}


// MARK: - Guarded profile lifecycle

struct CocoProfileLifecycleInventory: Equatable {
    struct Row: Equatable {
        let name: String
        let isDefault: Bool
        let gatewayRunning: Bool
    }
    let rows: [Row]
    let unfinished: Set<String>
    let active: String
    let current: String

    static func parse(profiles: Any, active: Any) -> Self? {
        guard let wrapper = profiles as? [String: Any],
              let raw = wrapper["profiles"] as? [[String: Any]],
              let unfinished = wrapper["unfinished_deletes"] as? [[String: Any]],
              let state = active as? [String: Any],
              let activeName = state["active"] as? String,
              let currentName = state["current"] as? String else { return nil }
        var rows: [Row] = []
        for item in raw {
            guard let name = item["name"] as? String, name == "default" || CocoProfileInventory.newName(name) == name,
                  let isDefault = item["is_default"] as? Bool, isDefault == (name == "default"),
                  let gatewayRunning = item["gateway_running"] as? Bool,
                  !rows.contains(where: { $0.name == name }) else { return nil }
            rows.append(Row(name: name, isDefault: isDefault, gatewayRunning: gatewayRunning))
        }
        let pending = unfinished.compactMap { $0["name"] as? String }
        guard pending.count == unfinished.count,
              rows.contains(where: { $0.name == activeName }),
              rows.contains(where: { $0.name == currentName }) else { return nil }
        return Self(rows: rows.sorted { $0.name < $1.name }, unfinished: Set(pending),
                    active: activeName, current: currentName)
    }

    func blocker(name: String, selected: String, replacement: String? = nil) -> String? {
        guard CocoProfileInventory.newName(name) == name,
              let row = rows.first(where: { $0.name == name }), !row.isDefault else {
            return "This profile can't be changed from Coco."
        }
        if name == selected || name == active || name == current {
            return "This profile is in use. Switch to another profile in Coco and on Hermes first."
        }
        if row.gatewayRunning { return "This profile is running on Hermes. Stop it there first." }
        if unfinished.contains(name) { return "Hermes is still finishing an earlier change to this profile." }
        if let replacement {
            guard CocoProfileInventory.newName(replacement) == replacement,
                  replacement != name, !rows.contains(where: { $0.name == replacement }),
                  !unfinished.contains(replacement) else { return "Choose a new name that isn't already used." }
        }
        return nil
    }

    func confirmsRemoval(_ name: String) -> Bool {
        !rows.contains(where: { $0.name == name })
    }

    func confirmsRename(_ name: String, to replacement: String) -> Bool {
        confirmsRemoval(name) && rows.contains(where: { $0.name == replacement && !$0.isDefault })
    }
}

private struct CocoProfileLifecyclePage: View {
    let scope: CocoSettingsScope
    let name: String
    let onResult: (String) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat
    @Environment(\.dismiss) private var dismiss
    @State private var inventory: CocoProfileLifecycleInventory?
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var reload = UUID()
    @State private var replacement = ""
    @State private var typedName = ""
    @State private var localBlock: String?
    @State private var busy = false
    @State private var attempted = false
    @State private var confirmRename = false
    @State private var confirmDelete = false
    @State private var problem: String?

    private var current: Bool {
        scope == CocoSettingsScope(connection) && scope.server.baseURL.scheme?.lowercased() == "https" &&
        scope.server.installID?.isEmpty == false
    }
    private var eligible: Bool {
        current && !busy && !attempted && status == .ready && localBlock == nil &&
        inventory?.blocker(name: name, selected: scope.profile) == nil && inventory != nil
    }
    private var newName: String? {
        guard let candidate = CocoProfileInventory.newName(replacement),
              let inventory, inventory.blocker(name: name, selected: scope.profile, replacement: candidate) == nil else { return nil }
        return candidate
    }

    var body: some View {
        CocoSettingsPage(title: name, onBack: { if !busy { dismiss() } }) {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "person.crop.circle", title: name,
                                subtitle: "Hermes profile", trailing: inventory?.rows.first(where: { $0.name == name })?.gatewayRunning == true ? "Running" : nil)
            }
            if let reason = inventory?.blocker(name: name, selected: scope.profile) { CocoSettingsNote(reason) }
            if let localBlock { CocoSettingsNote(localBlock) }
            if !current { CocoSettingsNote("Renaming and deleting need an HTTPS connection to a Hermes that Coco has verified. Close this page if the connection changed.") }
            CocoSettingsStatusView(status: current ? status : .disconnected, retry: { reload = UUID() })
            CocoSettingsGroup(title: "Rename") {
                CocoSettingsField(placeholder: "New name", text: $replacement)
                    .disabled(!eligible)
            }
            CocoSettingsNote("Hermes renames the profile everywhere it's used. Anything running in it may stop until it's set up again. Coco's saved chats for the old name aren't moved.")
            CocoSettingsButton(title: "Rename", busyTitle: "Checking Hermes…", busy: busy, enabled: eligible && newName != nil) {
                confirmRename = true
            }
            CocoSettingsGroup(title: "Delete") {
                CocoSettingsField(placeholder: "Type \(name) to confirm", text: $typedName)
                    .disabled(!eligible)
                CocoSettingsDivider()
                CocoSettingsRow(title: "Delete profile", destructive: true,
                                action: eligible && typedName == name ? { confirmDelete = true } : nil)
            }
            CocoSettingsNote("Deleting removes this profile's chats, files, memory, settings and keys from Hermes for good. Back it up first and make sure nothing else is using it.")
            if let problem { CocoSettingsNote(problem) }
        }
        .task(id: reload) { await load() }
        .interactiveDismissDisabled(busy)
        .onChange(of: current) { _, valid in
            if !valid { inventory = nil; confirmRename = false; confirmDelete = false; typedName = "" }
        }
        .confirmationDialog("Rename this profile?", isPresented: $confirmRename, titleVisibility: .visible) {
            Button("Rename") { if let candidate = newName { Task { await mutate(replacement: candidate) } } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Rename \(name) to \(newName ?? "") on Hermes. Stop any other clients or tasks using this profile before continuing.")
        }
        .confirmationDialog("Permanently delete \(name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete permanently", role: .destructive) { Task { await mutate(replacement: nil) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cannot be undone. Hermes will remove this profile and its data. Coco will not delete or move any local files.")
        }
    }

    private func read() async throws -> CocoProfileLifecycleInventory? {
        let (profiles, response) = try await connection.signedRequest(path: "api/profiles", stored: scope.server)
        guard scope.isCurrent(connection) else { return nil }
        guard let http = response as? HTTPURLResponse else { status = .failed; return nil }
        guard http.statusCode == 200 else { status = .failure(httpStatus: http.statusCode); return nil }
        let (active, activeResponse) = try await connection.signedRequest(path: "api/profiles/active", stored: scope.server)
        guard scope.isCurrent(connection) else { return nil }
        guard let activeHTTP = activeResponse as? HTTPURLResponse else { status = .failed; return nil }
        guard activeHTTP.statusCode == 200 else { status = .failure(httpStatus: activeHTTP.statusCode); return nil }
        guard let result = try CocoProfileLifecycleInventory.parse(
            profiles: JSONSerialization.jsonObject(with: profiles), active: JSONSerialization.jsonObject(with: active)) else {
            status = .failed; return nil
        }
        return result
    }

    private func load() async {
        guard current, !busy, !attempted else { return }
        status = .loading; inventory = nil; localBlock = nil
        do {
            guard let value = try await read(), scope.isCurrent(connection) else { return }
            inventory = value
            localBlock = chat.profileLifecycleBlocker(server: scope.server, profile: name)
            status = .ready
        } catch { if scope.isCurrent(connection) { status = .failed } }
    }

    private func mutate(replacement: String?) async {
        guard eligible, scope.isCurrent(connection), replacement != nil || typedName == name,
              replacement.map({ $0 == newName }) ?? true else { return }
        busy = true; attempted = true; problem = nil
        defer { busy = false }
        do {
            // Nothing has been sent yet: a failed pre-check leaves the page usable.
            guard let before = try await read(), scope.isCurrent(connection) else {
                if scope.isCurrent(connection) { problem = "Couldn't read the current profile list. Try again."; attempted = false }
                return
            }
            if let reason = before.blocker(name: name, selected: scope.profile, replacement: replacement) {
                problem = reason; attempted = false; return
            }
            if let reason = chat.profileLifecycleBlocker(server: scope.server, profile: name) {
                problem = reason; attempted = false; return
            }
            if let replacement, let reason = chat.profileLifecycleBlocker(server: scope.server, profile: replacement) {
                problem = "That new name can't be used yet. " + reason; attempted = false; return
            }
            guard scope.isCurrent(connection) else { return }
            let route = "api/profiles/" + name
            let data: Data
            let response: URLResponse
            if let replacement {
                (data, response) = try await connection.signedRequest(path: route, method: "PATCH",
                    json: ["new_name": replacement], stored: scope.server, allowRelogin: false)
            } else {
                (data, response) = try await connection.signedRequest(path: route, method: "DELETE",
                    stored: scope.server, allowRelogin: false)
            }
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let receipt = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  receipt["ok"] as? Bool == true,
                  replacement.map({ receipt["name"] as? String == $0 }) ?? true else {
                problem = "The operation is unconfirmed. Reopen Profiles before trying again."; return
            }
            guard let after = try await read(), scope.isCurrent(connection),
                  replacement.map({ after.confirmsRename(name, to: $0) }) ?? after.confirmsRemoval(name) else {
                if scope.isCurrent(connection) { problem = "Hermes accepted the request, but the profile list couldn't confirm it. Reopen Profiles to check." }
                return
            }
            if let replacement {
                onResult("\(name) is now called \(replacement). Check anything that runs in it on Hermes before using it.")
            } else if receipt["settlement_pending"] as? Bool == true || receipt["identity_settled"] as? Bool == false || after.unfinished.contains(name) {
                onResult("\(name) was deleted, but Hermes is still cleaning up. Finish that on Hermes before reusing the name.")
            } else {
                onResult("\(name) was deleted from Hermes. Nothing on this iPhone was changed.")
            }
            dismiss()
        } catch {
            if scope.isCurrent(connection) { problem = "The outcome is unconfirmed. Reopen Profiles and inspect the host before retrying." }
        }
    }
}
