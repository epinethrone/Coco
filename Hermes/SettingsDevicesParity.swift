import SwiftUI
import CoreImage.CIFilterBuiltins

// MARK: - Read-only host status sections
//
// Additive sections for the existing Devices and Messaging settings
// pages. They only display `HostDeviceStatusModel` snapshots: no control on
// these sections changes host state. Level 1 and 2 actions (screen control,
// lease takeover, pairing, relay linking, credentials) are not offered.

struct CocoHostStatusSection: View {
    enum Page { case devices, messaging }
    let page: Page
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat

    var body: some View {
        CocoHostStatusSectionBody(page: page, connection: connection, chat: chat)
    }
}

private struct CocoHostStatusSectionBody: View {
    let page: CocoHostStatusSection.Page
    @ObservedObject private var connection: HermesConnection
    @StateObject private var model: HostDeviceStatusModel
    @Environment(\.scenePhase) private var scenePhase

    init(page: CocoHostStatusSection.Page, connection: HermesConnection, chat: HermesChat) {
        self.page = page
        self.connection = connection
        _model = StateObject(wrappedValue: HostDeviceStatusModel(
            transport: LiveHostStatusTransport(connection: connection, chat: chat),
            scope: { [weak connection] in connection.flatMap(LiveHostStatusTransport.scope(of:)) }))
    }

    private var reads: Set<HostStatusRead> {
        switch page {
        case .devices: [.displayStatus, .computerUseStatus, .browserStatus]
        case .messaging: [.messagingRelay]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            switch page {
            case .devices: devices
            case .messaging: messaging
            }
            if page != .messaging {
                CocoSettingsGroup {
                    if model.loading {
                        CocoSettingsRow(icon: "arrow.clockwise", title: "Checking status…")
                    } else {
                        CocoSettingsRow(icon: "arrow.clockwise", title: "Refresh status", action: { Task { await model.refresh(reads) } })
                            .accessibilityHint("Reads the current status from your Mac. Nothing is changed.")
                    }
                }
            }
        }
        .task { await model.refresh(reads) }
        .onChange(of: connection.server) { _, _ in Task { await model.refresh(reads) } }
        .onChange(of: connection.state) { _, state in
            if state == .connected { Task { await model.refresh(reads) } } else { model.reset() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refresh(reads) } }
        }
    }

    // MARK: Devices

    @ViewBuilder private var devices: some View {
        CocoSettingsGroup(title: "Your Mac") {
            CocoSettingsRow(icon: "display", title: "Screen", trailing: displayLabel)
            if let display = model.snapshot.display.value, display.installed, display.running {
                CocoSettingsDivider(leading: 62)
                CocoSettingsRow(icon: "hand.raised", title: "In control", trailing: holderLabel(display.holder))
            }
            CocoSettingsDivider(leading: 62)
            CocoSettingsRow(icon: "cursorarrow.rays", title: "Computer use", trailing: computerUseLabel)
            CocoSettingsDivider(leading: 62)
            CocoSettingsRow(icon: "globe", title: "Browser", trailing: browserLabel)
        }
    }

    private var displayLabel: String {
        switch model.snapshot.display {
        case .unknown: return model.loading ? "Checking…" : "Not checked"
        case .unsupported: return "Not supported on this host"
        case .unavailable: return "Unavailable"
        case .ready(let status):
            if !status.installed { return "Not installed" }
            return status.running ? "Running" : "Stopped"
        }
    }

    private func holderLabel(_ holder: HostDisplayStatus.Holder) -> String {
        switch holder {
        case .agent: "Hermes"
        case .human: "A person"
        case .unknown: "Unknown"
        }
    }

    private var computerUseLabel: String {
        switch model.snapshot.computerUse {
        case .unknown: return model.loading ? "Checking…" : "Not checked"
        case .unsupported: return "Not supported on this host"
        case .unavailable: return "Unavailable"
        case .ready(let status):
            if !status.installed { return "Not installed" }
            switch status.ready {
            case true?: return "Ready"
            case false?: return "Not ready"
            case nil: return "Unknown"
            }
        }
    }

    // MARK: Browser

    private var browserLabel: String {
        switch model.snapshot.browser {
        case .unknown: model.loading ? "Checking…" : "Not checked"
        case .unsupported: "Not supported on this host"
        case .unavailable: "Unavailable"
        case .ready(let status): status.connected ? "Connected" : "Not connected"
        }
    }

    // MARK: Messaging

    /// Team Gateway only: per-channel state and setup live on the Messaging
    /// channels page itself (`CocoMessagingSettings`).
    @ViewBuilder private var messaging: some View {
        switch model.snapshot.relay {
        case .ready(let platforms) where !platforms.isEmpty:
            CocoSettingsGroup(title: "Team Gateway") {
                ForEach(platforms) { platform in
                    CocoSettingsRow(icon: CocoMessagingIcon.symbol(for: platform.platform), artwork: BrandIcon.asset(for: platform.platform),
                                    title: platform.platform.capitalized,
                                    trailing: platform.linkedAccounts == 1 ? "1 linked account"
                                        : "\(platform.linkedAccounts) linked accounts")
                    if platform.id != platforms.last?.id { CocoSettingsDivider() }
                }
            }
            CocoSettingsNote("Accounts linked through Team Gateway. Linking and unlinking stay on your Mac.")
        default:
            EmptyView()
        }
    }
}

// MARK: - Messaging channels
//
// Host contract (hermes_cli/web_routers/messaging.py, ops.py):
//   GET    api/messaging/platforms?profile=            channels, their state and fields, catalog
//   PUT    api/messaging/platforms/{id}                {enabled?, env, profile}; answers hot_served/live
//   POST   api/messaging/platforms/{id}/test           {ok, state, message}
//   POST   api/messaging/catalog/{name}/install        {profile}; answers ok/error
//   POST   api/messaging/whatsapp/onboarding/start     {mode, allowed_users, profile, reset_session}
//   GET    api/messaging/whatsapp/onboarding/{id}      status starting|installing|waiting|connected|error|...
//   POST   api/messaging/whatsapp/onboarding/{id}/apply
//   DELETE api/messaging/whatsapp/onboarding/{id}
//   POST   api/messaging/telegram/onboarding/start     {bot_name}; answers deep_link, qr_payload
//   GET    api/messaging/telegram/onboarding/{id}      waiting | ready (bot_username, owner_user_id); 410 expired
//   POST   api/messaging/telegram/onboarding/{id}/apply {allowed_user_ids, profile}
//   DELETE api/messaging/telegram/onboarding/{id}
//   GET    api/pairing?profile=                        pending and approved messaging users
//   POST   api/pairing/approve                         {platform, request_id, profile}
//   POST   api/gateway/start?profile=

/// The one place channel artwork is chosen.
enum CocoMessagingIcon {
    static func symbol(for id: String) -> String { ConnectorsView.icon(for: id) }
}

struct MessagingChannel: Identifiable, Equatable {
    struct Field: Identifiable, Equatable {
        let key: String
        let prompt: String
        let detail: String
        let required: Bool
        let isSet: Bool
        let isPassword: Bool
        let isList: Bool
        let advanced: Bool
        let value: String?
        var id: String { key }
    }
    let id: String
    let name: String
    let description: String
    let docsURL: URL?
    let enabled: Bool
    let configured: Bool
    let gatewayRunning: Bool
    let state: String
    let errorMessage: String?
    let relayFronted: Bool
    let fields: [Field]

    var isSetUp: Bool { enabled || configured }
    /// Ways for other software to reach Hermes, rather than apps to chat in.
    var isForDevelopers: Bool {
        ["api_server", "webhook", "a2a", "msgraph_webhook", "push", "raft", "relay", "buzz"].contains(id)
    }
    /// What the channel is for. The host's own text describes how it is built.
    var summary: String {
        switch id {
        case "telegram": "Chat in Telegram, including groups"
        case "discord": "Chat in Discord messages and channels"
        case "slack": "Chat in your Slack workspace"
        case "mattermost": "Chat in Mattermost"
        case "matrix": "Chat in Matrix rooms"
        case "whatsapp": "Chat in WhatsApp by linking your account"
        case "whatsapp_cloud": "Chat through a WhatsApp Business number"
        case "signal": "Chat in Signal"
        case "bluebubbles": "Chat in iMessage through your own Mac"
        case "photon": "Chat in iMessage through Photon's service"
        case "email": "Send and receive email"
        case "sms": "Text messages through a Twilio number"
        case "google_chat": "Chat in Google Chat"
        case "teams": "Chat in Microsoft Teams"
        case "line": "Chat in LINE"
        case "irc": "Chat in an IRC channel"
        case "ntfy": "Chat through ntfy notifications"
        case "simplex": "Chat in SimpleX"
        case "api_server": "Let other apps talk to Hermes"
        case "webhook": "Let services like GitHub notify Hermes"
        case "a2a": "Let other agents send Hermes tasks"
        case "msgraph_webhook": "Get notified about Teams meetings and Outlook"
        case "push": "Notifications for the Hermes mobile app"
        case "raft": "Join a Raft workspace"
        case "relay": "Pass messages through a relay"
        case "buzz": "Chat in Buzz"
        default: ToolsetsView.plain(description)
        }
    }
    var stateLabel: String { HostStatusParser.channelLabel(state) }
    var hasGuidedSetup: Bool { id == "whatsapp" || id == "telegram" }

    /// The host's sentence with its environment names replaced by the field labels.
    func humanize(_ text: String) -> String {
        fields.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.prompt) }
    }
}

struct MessagingCatalogEntry: Identifiable, Equatable {
    let name: String
    let title: String
    let summary: String
    let disclosure: String
    let blockedReason: String
    var id: String { name }
}

struct MessagingPairingRequest: Identifiable, Equatable {
    let platform: String
    let requestID: String
    let userName: String
    let userID: String
    let ageMinutes: Int?
    var id: String { platform + "/" + requestID }
}

enum MessagingParser {
    /// Catalogue entries the host lists only by package name.
    private static let displayNames = ["feishu": "Feishu / Lark", "homeassistant": "Home Assistant", "qqbot": "QQ",
                                       "weixin": "WeChat", "xchat": "XChat"]

    static func channels(_ object: Any) -> (channels: [MessagingChannel], catalog: [MessagingCatalogEntry])? {
        guard let object = object as? [String: Any], let rows = object["platforms"] as? [[String: Any]] else { return nil }
        var channels: [MessagingChannel] = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty, let state = row["state"] as? String,
                  let enabled = row["enabled"] as? Bool, let configured = row["configured"] as? Bool,
                  !channels.contains(where: { $0.id == id }) else { return nil }
            let fields = (row["env_vars"] as? [[String: Any]] ?? []).compactMap { env -> MessagingChannel.Field? in
                guard let key = env["key"] as? String, !key.isEmpty else { return nil }
                let prompt = (env["prompt"] as? String).flatMap { $0.isEmpty || $0 == key ? nil : $0 }
                let detail = [(env["description"] as? String) ?? "", (env["help"] as? String) ?? ""]
                    .first { !$0.isEmpty } ?? ""
                let isPassword = env["is_password"] as? Bool ?? true
                return MessagingChannel.Field(
                    key: key, prompt: prompt ?? key.replacingOccurrences(of: "_", with: " ").capitalized,
                    detail: detail, required: env["required"] as? Bool ?? false,
                    isSet: env["is_set"] as? Bool ?? false, isPassword: isPassword,
                    isList: !isPassword && (env["is_list"] as? Bool ?? false),
                    advanced: env["advanced"] as? Bool ?? false,
                    value: isPassword ? nil : env["value"] as? String)
            }
            let docs = (row["docs_url"] as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
            channels.append(MessagingChannel(
                id: id, name: (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id,
                description: row["description"] as? String ?? "", docsURL: docs,
                enabled: enabled, configured: configured,
                gatewayRunning: row["gateway_running"] as? Bool ?? false, state: state,
                errorMessage: (row["error_message"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(300)) },
                relayFronted: row["relay_fronted"] as? Bool ?? false, fields: fields))
        }
        let catalog = (object["available"] as? [[String: Any]] ?? []).compactMap { row -> MessagingCatalogEntry? in
            guard let name = row["name"] as? String, !name.isEmpty else { return nil }
            let title = (row["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
            return MessagingCatalogEntry(name: name, title: title == name ? displayNames[name] ?? title : title,
                                         summary: ToolsetsView.plain(row["summary"] as? String ?? ""),
                                         disclosure: row["disclosure"] as? String ?? "",
                                         blockedReason: row["blocked_reason"] as? String ?? "")
        }
        return (channels, catalog)
    }

    static func pending(_ object: Any) -> [MessagingPairingRequest]? {
        guard let object = object as? [String: Any], let rows = object["pending"] as? [[String: Any]] else { return nil }
        return rows.compactMap { row in
            guard let platform = row["platform"] as? String, let id = row["request_id"] as? String, !id.isEmpty else { return nil }
            return MessagingPairingRequest(platform: platform, requestID: id,
                                           userName: row["user_name"] as? String ?? "",
                                           userID: row["user_id"] as? String ?? "",
                                           ageMinutes: row["age_minutes"] as? Int)
        }
    }

    static func approvedCount(_ object: Any) -> [String: Int] {
        guard let object = object as? [String: Any], let rows = object["approved"] as? [[String: Any]] else { return [:] }
        var counts: [String: Int] = [:]
        for row in rows { if let platform = row["platform"] as? String { counts[platform, default: 0] += 1 } }
        return counts
    }
}

/// Channel inventory for one captured scope. Late replies for an older scope
/// or request are dropped; every write is followed by a fresh read.
@MainActor
final class MessagingChannelsModel: ObservableObject {
    @Published private(set) var status: CocoSettingsReadStatus = .disconnected
    @Published private(set) var channels: [MessagingChannel] = []
    @Published private(set) var catalog: [MessagingCatalogEntry] = []
    @Published private(set) var pending: [MessagingPairingRequest] = []
    @Published private(set) var approved: [String: Int] = [:]
    @Published private(set) var scope: CocoSettingsScope?
    @Published private(set) var busy = false
    private var ticket = UUID()

    func channel(_ id: String) -> MessagingChannel? { channels.first { $0.id == id } }
    var gatewayStopped: Bool { channels.contains { $0.enabled && $0.configured && !$0.gatewayRunning } }

    func load(connection: HermesConnection) async {
        let current = CocoSettingsScope(connection)
        let request = UUID(); ticket = request
        if current != scope { channels = []; catalog = []; pending = []; approved = [:] }
        scope = current
        guard let current else { status = .disconnected; return }
        if channels.isEmpty { status = .loading }
        do {
            let (data, response) = try await connection.signedRequest(path: "api/messaging/platforms",
                                                                      query: current.query, stored: current.server)
            guard ticket == request, current.isCurrent(connection) else { return }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let parsed = MessagingParser.channels(try JSONSerialization.jsonObject(with: data)) else {
                channels = []; catalog = []
                status = code == 200 ? .failed : .failure(httpStatus: code)
                return
            }
            channels = parsed.channels; catalog = parsed.catalog
            status = parsed.channels.isEmpty ? .empty : .ready
        } catch {
            guard ticket == request, current.isCurrent(connection) else { return }
            channels = []; catalog = []; status = .failed
            return
        }
        // Pairing requests are optional; a failed read hides them rather than showing none.
        if let (data, response) = try? await connection.signedRequest(path: "api/pairing", query: current.query, stored: current.server),
           ticket == request, current.isCurrent(connection),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let object = try? JSONSerialization.jsonObject(with: data) {
            pending = MessagingParser.pending(object) ?? []
            approved = MessagingParser.approvedCount(object)
        }
    }

    private func writable(_ scope: CocoSettingsScope, _ connection: HermesConnection) -> Bool {
        scope == self.scope && scope.isCurrent(connection) && scope.server.baseURL.scheme?.lowercased() == "https" && !busy
    }

    /// Runs one write, then reloads. Returns the sentence to show.
    private func write(_ connection: HermesConnection, _ scope: CocoSettingsScope, path: String, method: String,
                       json: Any, query: [URLQueryItem]? = nil,
                       interpret: (Int, [String: Any]?, Data) -> String) async -> String? {
        guard writable(scope, connection) else { return "Changing channels needs an HTTPS connection to Hermes." }
        busy = true
        defer { busy = false }
        let message: String
        do {
            let (data, response) = try await connection.signedRequest(path: path, method: method, json: json,
                query: query ?? scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return nil }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            message = interpret(code, try? JSONSerialization.jsonObject(with: data) as? [String: Any], data)
        } catch {
            guard scope.isCurrent(connection) else { return nil }
            message = "The change is unconfirmed. The page shows what Hermes reports now."
        }
        await load(connection: connection)
        return message
    }

    func setEnabled(_ channel: MessagingChannel, _ enabled: Bool, connection: HermesConnection, scope: CocoSettingsScope) async -> String? {
        let result = await write(connection, scope, path: "api/messaging/platforms/\(channel.id)", method: "PUT",
                                 json: ["enabled": enabled, "profile": scope.profile]) { code, object, data in
            guard code == 200, object?["ok"] as? Bool == true else {
                return CocoHostDetail.message(data).map { "Hermes did not change \(channel.name): \($0)" }
                    ?? "Hermes did not confirm the change to \(channel.name)."
            }
            if object?["hot_served"] as? Bool == true { return enabled ? "\(channel.name) is turned on." : "\(channel.name) is turned off." }
            return "Saved. Restart the messaging gateway on your Mac to apply it."
        }
        if let after = self.channel(channel.id), after.enabled != enabled, scope.isCurrent(connection) {
            return "Hermes still reports \(channel.name) as \(after.enabled ? "on" : "off")."
        }
        return result
    }

    func save(_ values: [String: String], for channel: MessagingChannel, connection: HermesConnection, scope: CocoSettingsScope) async -> String? {
        let result = await write(connection, scope, path: "api/messaging/platforms/\(channel.id)", method: "PUT",
                                 json: ["env": values, "profile": scope.profile]) { code, object, data in
            guard code == 200, object?["ok"] as? Bool == true else {
                return CocoHostDetail.message(data).map { "Hermes did not save the settings: \(channel.humanize($0))" }
                    ?? "Hermes did not confirm the settings were saved."
            }
            return "Saved on your Mac."
        }
        if let after = self.channel(channel.id), scope.isCurrent(connection),
           after.fields.filter({ values[$0.key] != nil }).contains(where: { !$0.isSet }) {
            return "Hermes answered, but not every setting reads back as saved."
        }
        return result
    }

    func test(_ channel: MessagingChannel, connection: HermesConnection, scope: CocoSettingsScope) async -> String? {
        guard scope.isCurrent(connection) else { return nil }
        busy = true
        defer { busy = false }
        do {
            let (data, response) = try await connection.signedRequest(path: "api/messaging/platforms/\(channel.id)/test",
                method: "POST", json: [String: Any](), query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return nil }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let message = object["message"] as? String else {
                return CocoHostDetail.message(data) ?? "Hermes could not check \(channel.name)."
            }
            return channel.humanize(String(message.prefix(400)))
        } catch {
            return scope.isCurrent(connection) ? "Hermes could not be reached to check \(channel.name)." : nil
        }
    }

    func approve(_ request: MessagingPairingRequest, connection: HermesConnection, scope: CocoSettingsScope) async -> String? {
        await write(connection, scope, path: "api/pairing/approve", method: "POST",
                    json: ["platform": request.platform, "request_id": request.requestID, "profile": scope.profile]) { code, object, data in
            code == 200 && object?["ok"] as? Bool == true
                ? "\(request.userName.isEmpty ? "They" : request.userName) can now message Hermes."
                : CocoHostDetail.message(data) ?? "Hermes did not confirm the approval."
        }
    }

    func startGateway(connection: HermesConnection, scope: CocoSettingsScope) async -> String? {
        let result = await write(connection, scope, path: "api/gateway/start", method: "POST", json: [String: Any]()) { code, object, data in
            code == 200 && object?["ok"] as? Bool == true
                ? "Starting the messaging gateway. Channels connect in a few seconds."
                : CocoHostDetail.message(data) ?? "Hermes did not start the messaging gateway."
        }
        try? await Task.sleep(for: .seconds(4))
        if scope.isCurrent(connection) { await load(connection: connection) }
        return result
    }

    func install(_ entry: MessagingCatalogEntry, connection: HermesConnection, scope: CocoSettingsScope) async -> String? {
        await write(connection, scope, path: "api/messaging/catalog/\(entry.name)/install", method: "POST",
                    json: ["profile": scope.profile]) { code, object, data in
            guard code == 200, let object else { return CocoHostDetail.message(data) ?? "Hermes did not confirm the install." }
            if object["ok"] as? Bool == true { return "\(entry.title) was added. Set it up below." }
            return (object["error"] as? String).map { "Hermes did not add \(entry.title): \(String($0.prefix(300)))" }
                ?? "Hermes did not add \(entry.title)."
        }
    }
}

// MARK: Channel detail

struct MessagingChannelPage: View {
    let channelID: String
    @ObservedObject var model: MessagingChannelsModel
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var drafts: [String: String] = [:]
    @State private var showAdvanced = false
    @State private var notice: String?
    @State private var approving: MessagingPairingRequest?
    @State private var guided = false

    private var current: Bool { scope.isCurrent(connection) && model.scope == scope }
    private var https: Bool { scope.server.baseURL.scheme?.lowercased() == "https" }

    var body: some View {
        let channel = model.channel(channelID)
        CocoSettingsPage(title: channel?.name ?? "Channel", onBack: { dismiss() }) {
            if !current {
                CocoSettingsNote("The connection or profile changed. Close this page.")
            } else if let channel {
                content(channel)
            } else {
                CocoSettingsNote("Hermes no longer lists this channel.")
            }
            if let notice { CocoSettingsNote(notice) }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .scrollDismissesKeyboard(.interactively)
        .sheet(isPresented: $guided, onDismiss: { Task { await model.load(connection: connection) } }) {
            if channelID == "whatsapp" {
                WhatsAppSetupPage(model: model, scope: scope)
            } else {
                TelegramSetupPage(model: model, scope: scope)
            }
        }
        .confirmationDialog("Let this person message Hermes?", isPresented: Binding(
            get: { approving != nil }, set: { if !$0 { approving = nil } }), titleVisibility: .visible,
            presenting: approving) { request in
            Button("Approve") {
                approving = nil
                Task { notice = await model.approve(request, connection: connection, scope: scope) }
            }
            Button("Cancel", role: .cancel) { approving = nil }
        } message: { request in
            Text("\(request.userName.isEmpty ? "This person" : request.userName) will be able to chat with Hermes on \(scope.profile), with the same access as you have given Hermes.")
        }
    }

    @ViewBuilder private func content(_ channel: MessagingChannel) -> some View {
        CocoSettingsIntro(icon: CocoMessagingIcon.symbol(for: channel.id), artwork: BrandIcon.asset(for: channel.id), title: channel.name,
                          text: channel.summary.isEmpty ? "Chat with Hermes in \(channel.name)." : channel.summary + ".")
        CocoSettingsGroup(title: "Status") {
            CocoSettingsRow(title: "Connection", subtitle: channel.errorMessage.map(channel.humanize), trailing: channel.stateLabel)
            CocoSettingsDivider()
            CocoSettingsRow(icon: "stethoscope", title: model.busy ? "Checking…" : "Check connection",
                            action: model.busy ? nil : { Task { notice = await model.test(channel, connection: connection, scope: scope) } })
        }
        if channel.relayFronted {
            CocoSettingsNote("This channel runs through Team Gateway on your Mac. Accounts are linked there.")
        }
        CocoSettingsGroup {
            CocoSettingsToggle(title: "Turned on", subtitle: channel.configured ? nil : "Finish setup below first",
                               isOn: Binding(get: { channel.enabled }, set: { value in
                Task { notice = await model.setEnabled(channel, value, connection: connection, scope: scope) }
            }))
            .disabled(model.busy || !https)
            if channel.hasGuidedSetup {
                CocoSettingsDivider()
                CocoSettingsRow(icon: "qrcode", title: channel.id == "whatsapp" ? "Link WhatsApp with a QR code" : "Create a Telegram bot",
                                subtitle: channel.configured ? "Replaces the current setup" : "The easiest way to set up",
                                action: https && !model.busy ? { guided = true } : nil)
            }
        }
        fields(channel)
        let requests = model.pending.filter { $0.platform == channel.id }
        if !requests.isEmpty || (model.approved[channel.id] ?? 0) > 0 {
            CocoSettingsGroup(title: "People") {
                if let count = model.approved[channel.id], count > 0 {
                    CocoSettingsRow(icon: "person.2", title: count == 1 ? "1 person can message Hermes" : "\(count) people can message Hermes")
                    if !requests.isEmpty { CocoSettingsDivider(leading: 60) }
                }
                ForEach(requests) { request in
                    CocoSettingsRow(icon: "person.crop.circle.badge.questionmark",
                                    title: request.userName.isEmpty ? "Someone" : request.userName,
                                    subtitle: request.ageMinutes.map { "Asked \($0) min ago · tap to approve" } ?? "Tap to approve",
                                    action: https && !model.busy ? { approving = request } : nil)
                    if request.id != requests.last?.id { CocoSettingsDivider(leading: 60) }
                }
            }
        }
        if let docs = channel.docsURL {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "book", title: "Setup guide", action: { openURL(docs) })
            }
        }
        if !https { CocoSettingsNote("Setting up channels needs an HTTPS connection to Hermes, because it sends sign-in details.") }
    }

    @ViewBuilder private func fields(_ channel: MessagingChannel) -> some View {
        let visible = channel.fields.filter { showAdvanced || !$0.advanced }
        if !channel.fields.isEmpty {
            CocoSettingsGroup(title: "Settings") {
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, field in
                    if index > 0 { CocoSettingsDivider() }
                    VStack(alignment: .leading, spacing: 0) {
                        CocoSettingsLabeledField(
                            title: field.prompt,
                            placeholder: field.isSet ? (field.isPassword ? "Saved" : (field.value ?? "Saved"))
                                : (field.required ? "Required" : "Optional"),
                            text: Binding(get: { drafts[field.key] ?? "" }, set: { drafts[field.key] = $0 }),
                            secure: field.isPassword)
                        if !field.detail.isEmpty {
                            Text(field.detail).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                                .lineLimit(3)
                                .padding(.horizontal, 20).padding(.bottom, 12)
                        }
                    }
                }
                if channel.fields.contains(where: \.advanced) {
                    if !visible.isEmpty { CocoSettingsDivider() }
                    CocoSettingsToggle(title: "Show advanced settings", isOn: $showAdvanced)
                }
            }
            CocoSettingsNote("Saved values stay on your Mac and are never shown again. Leave a field empty to keep what is saved.")
            let changed = drafts.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            CocoSettingsButton(title: "Save settings", busyTitle: "Saving…", busy: model.busy,
                               enabled: https && !changed.isEmpty) {
                let values = changed.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                Task {
                    notice = await model.save(values, for: channel, connection: connection, scope: scope)
                    drafts = [:]
                }
            }
        }
    }
}

// MARK: Guided setup

enum CocoQRCode {
    static func image(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

private struct CocoQRCodeView: View {
    let payload: String
    let label: String
    var body: some View {
        if let image = CocoQRCode.image(payload) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 240)
                .padding(16)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .frame(maxWidth: .infinity)
                .accessibilityLabel(label)
        }
    }
}

/// One guided-setup attempt: start, poll, apply or cancel. The attempt is
/// abandoned (and cancelled on the host) when the page closes unapplied.
private enum GuidedPhase: Equatable {
    case idle, starting, waiting, ready, applying, done(String), failed(String)
}

private struct WhatsAppSetupPage: View {
    @ObservedObject var model: MessagingChannelsModel
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var mode = "bot"
    @State private var allowed = ""
    @State private var phase: GuidedPhase = .idle
    @State private var pairingID: String?
    @State private var qr: String?
    @State private var account: String?
    @State private var problem: String?
    @State private var confirmReset = false

    var body: some View {
        CocoSettingsPage(title: "Link WhatsApp", onBack: close) {
            CocoSettingsIntro(icon: CocoMessagingIcon.symbol(for: "whatsapp"), artwork: BrandIcon.asset(for: "whatsapp"), title: "WhatsApp",
                              text: "Hermes links to WhatsApp like WhatsApp Web does, from your Mac.")
            switch phase {
            case .idle, .failed:
                CocoSettingsGroup {
                    CocoSettingsPicker(title: "Number", selection: $mode,
                                       options: [("bot", "A separate number for Hermes"), ("self-chat", "My own number")])
                    CocoSettingsDivider()
                    CocoSettingsLabeledField(title: "Who can chat", placeholder: mode == "self-chat" ? "Just me" : "Phone numbers",
                                             text: $allowed, keyboard: .numbersAndPunctuation)
                }
                CocoSettingsNote(mode == "self-chat"
                    ? "You chat with Hermes by messaging yourself on WhatsApp."
                    : "Use a second WhatsApp number for Hermes. List the phone numbers allowed to chat with it, separated by commas; others must ask for approval.")
                if case .failed(let message) = phase { CocoSettingsNote(message) }
                CocoSettingsButton(title: "Show QR code") { Task { await start(reset: false) } }
            case .starting:
                CocoSettingsStatusView(status: .loading)
                CocoSettingsNote("Preparing WhatsApp on your Mac. The first time can take a minute.")
            case .waiting:
                if let qr { CocoQRCodeView(payload: qr, label: "WhatsApp link code") }
                CocoSettingsNote("On the phone with the WhatsApp number Hermes should use, open WhatsApp, go to Settings, Linked devices, Link a device, and scan this code. If that is this iPhone, open this page on another screen or use the dashboard on your Mac.")
            case .ready:
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "checkmark.circle", title: "Linked", subtitle: account)
                }
                if let problem { CocoSettingsNote(problem) }
                CocoSettingsButton(title: "Save and restart messaging") { Task { await apply() } }
                CocoSettingsGroup {
                    CocoSettingsRow(title: "Link a different number", destructive: true, action: { confirmReset = true })
                }
            case .applying:
                CocoSettingsStatusView(status: .loading)
            case .done(let message):
                CocoSettingsNote(message)
                CocoSettingsButton(title: "Done") { dismiss() }
            }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .interactiveDismissDisabled(phase == .applying)
        .task(id: pairingID) { await poll() }
        .onDisappear { cancelOnHost() }
        .confirmationDialog("Link a different WhatsApp number?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Unlink and show a new code", role: .destructive) { Task { await start(reset: true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes moves the current WhatsApp link aside on your Mac and shows a new code.")
        }
    }

    private func close() { dismiss() }

    private func cancelOnHost() {
        guard let id = pairingID, phase != .applying else { return }
        pairingID = nil
        if case .done = phase { return }
        Task { _ = try? await connection.signedRequest(path: "api/messaging/whatsapp/onboarding/\(id)", method: "DELETE",
                                                       stored: scope.server, allowRelogin: false) }
    }

    private func absorb(_ object: [String: Any]) {
        let status = object["status"] as? String ?? ""
        switch status {
        case "connected":
            let name = object["account_name"] as? String
            let phone = object["account_phone"] as? String
            account = [name, phone].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
            if account?.isEmpty == true { account = nil }
            phase = .ready
        case "waiting":
            qr = (object["qr_payload"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            phase = qr == nil ? .starting : .waiting
        case "starting", "installing":
            phase = .starting
        case "error":
            pairingID = nil
            phase = .failed((object["error"] as? String).map { "WhatsApp setup stopped: \(String($0.prefix(300)))" } ?? "WhatsApp setup stopped. Try again.")
        default:
            pairingID = nil
            phase = .failed("WhatsApp setup ended. Try again.")
        }
    }

    private func start(reset: Bool) async {
        guard scope.isCurrent(connection), scope.server.baseURL.scheme?.lowercased() == "https" else {
            phase = .failed("Setting up WhatsApp needs an HTTPS connection to Hermes."); return
        }
        cancelOnHost()
        phase = .starting; qr = nil; account = nil
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/messaging/whatsapp/onboarding/start", method: "POST",
                json: ["mode": mode, "allowed_users": allowed, "profile": scope.profile, "reset_session": reset],
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["pairing_id"] as? String, !id.isEmpty else {
                phase = .failed(CocoHostDetail.message(data) ?? "Hermes could not start WhatsApp setup.")
                return
            }
            absorb(object)
            pairingID = id
        } catch {
            if scope.isCurrent(connection) { phase = .failed("Hermes could not be reached. Try again.") }
        }
    }

    private func poll() async {
        guard let id = pairingID else { return }
        while !Task.isCancelled, pairingID == id, phase == .starting || phase == .waiting {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, pairingID == id, scope.isCurrent(connection) else { return }
            guard let (data, response) = try? await connection.signedRequest(
                path: "api/messaging/whatsapp/onboarding/\(id)", stored: scope.server),
                  pairingID == id, scope.isCurrent(connection) else { continue }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 410 || code == 404 {
                pairingID = nil
                phase = .failed(CocoHostDetail.message(data) ?? "The code expired. Show a new one.")
                return
            }
            if code == 200, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { absorb(object) }
        }
    }

    private func apply() async {
        guard let id = pairingID, scope.isCurrent(connection) else { return }
        phase = .applying; problem = nil
        var body: [String: Any] = ["mode": mode, "profile": scope.profile]
        if !allowed.trimmingCharacters(in: .whitespaces).isEmpty { body["allowed_users"] = allowed }
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/messaging/whatsapp/onboarding/\(id)/apply", method: "POST", json: body,
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard (response as? HTTPURLResponse)?.statusCode == 200, object?["ok"] as? Bool == true else {
                phase = .ready
                problem = CocoHostDetail.message(data) ?? "Hermes did not save the WhatsApp setup. Try again."
                return
            }
            pairingID = nil
            phase = .done(object?["needs_restart"] as? Bool == true
                ? "WhatsApp is saved. Restart the messaging gateway on your Mac to connect it."
                : "WhatsApp is saved and messaging is restarting. It connects in a few seconds.")
            await model.load(connection: connection)
        } catch {
            if scope.isCurrent(connection) {
                pairingID = nil
                phase = .done("Saving is unconfirmed. Check the WhatsApp channel's status.")
            }
        }
    }
}

private struct TelegramSetupPage: View {
    @ObservedObject var model: MessagingChannelsModel
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var botName = ""
    @State private var phase: GuidedPhase = .idle
    @State private var pairingID: String?
    @State private var link: URL?
    @State private var qr: String?
    @State private var botUsername: String?
    @State private var userIDs = ""
    @State private var problem: String?

    var body: some View {
        CocoSettingsPage(title: "Telegram bot", onBack: { dismiss() }) {
            CocoSettingsIntro(icon: CocoMessagingIcon.symbol(for: "telegram"), artwork: BrandIcon.asset(for: "telegram"), title: "Telegram",
                              text: "Hermes creates a Telegram bot for you to chat with.")
            switch phase {
            case .idle, .failed:
                CocoSettingsGroup {
                    CocoSettingsLabeledField(title: "Bot name", placeholder: "Hermes Agent", text: $botName)
                }
                CocoSettingsNote("Hermes uses the Nous Research setup service to create the bot. You confirm it in Telegram.")
                if case .failed(let message) = phase { CocoSettingsNote(message) }
                CocoSettingsButton(title: "Start") { Task { await start() } }
            case .starting:
                CocoSettingsStatusView(status: .loading)
            case .waiting:
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "paperplane", title: "Open Telegram", subtitle: "Follow the steps there, then come back",
                                    action: link.map { url in { openURL(url) } })
                }
                if let qr { CocoQRCodeView(payload: qr, label: "Telegram setup code") }
                CocoSettingsNote("If Telegram is on another device, scan this code there. Coco waits for Telegram to confirm.")
            case .ready:
                CocoSettingsGroup {
                    CocoSettingsRow(icon: "checkmark.circle", title: "Bot created", subtitle: botUsername.map { "@" + $0 })
                    CocoSettingsDivider()
                    CocoSettingsLabeledField(title: "Your user ID", placeholder: "Telegram user ID", text: $userIDs, keyboard: .numbersAndPunctuation)
                }
                CocoSettingsNote("Only these Telegram users can chat with the bot. Separate several IDs with commas.")
                if let problem { CocoSettingsNote(problem) }
                CocoSettingsButton(title: "Save and restart messaging", enabled: !ids.isEmpty) { Task { await apply() } }
            case .applying:
                CocoSettingsStatusView(status: .loading)
            case .done(let message):
                CocoSettingsNote(message)
                CocoSettingsButton(title: "Done") { dismiss() }
            }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .interactiveDismissDisabled(phase == .applying)
        .task(id: pairingID) { await poll() }
        .onDisappear { cancelOnHost() }
    }

    private var ids: [String] {
        userIDs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Only Telegram's own links open from here.
    private static func safeLink(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "tg" { return url }
        guard scheme == "https", let host = url.host?.lowercased() else { return nil }
        return ["t.me", "telegram.me"].contains(host) ? url : nil
    }

    private func cancelOnHost() {
        guard let id = pairingID, phase != .applying else { return }
        pairingID = nil
        if case .done = phase { return }
        Task { _ = try? await connection.signedRequest(path: "api/messaging/telegram/onboarding/\(id)", method: "DELETE",
                                                       stored: scope.server, allowRelogin: false) }
    }

    private func start() async {
        guard scope.isCurrent(connection), scope.server.baseURL.scheme?.lowercased() == "https" else {
            phase = .failed("Setting up Telegram needs an HTTPS connection to Hermes."); return
        }
        phase = .starting
        var body: [String: Any] = [:]
        let name = botName.trimmingCharacters(in: .whitespaces)
        if !name.isEmpty { body["bot_name"] = name }
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/messaging/telegram/onboarding/start", method: "POST", json: body,
                stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["pairing_id"] as? String, !id.isEmpty else {
                phase = .failed(CocoHostDetail.message(data) ?? "Hermes could not start Telegram setup.")
                return
            }
            link = Self.safeLink(object["deep_link"] as? String)
            qr = (object["qr_payload"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            phase = .waiting
            pairingID = id
        } catch {
            if scope.isCurrent(connection) { phase = .failed("Hermes could not be reached. Try again.") }
        }
    }

    private func poll() async {
        guard let id = pairingID else { return }
        while !Task.isCancelled, pairingID == id, phase == .waiting {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, pairingID == id, scope.isCurrent(connection) else { return }
            guard let (data, response) = try? await connection.signedRequest(
                path: "api/messaging/telegram/onboarding/\(id)", stored: scope.server),
                  pairingID == id, scope.isCurrent(connection) else { continue }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 410 || code == 404 {
                pairingID = nil
                phase = .failed(CocoHostDetail.message(data) ?? "Telegram setup expired. Start again.")
                return
            }
            guard code == 200, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if object["status"] as? String == "ready" {
                botUsername = (object["bot_username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                if userIDs.isEmpty, let owner = object["owner_user_id"] as? String { userIDs = owner }
                phase = .ready
            }
        }
    }

    private func apply() async {
        guard let id = pairingID, scope.isCurrent(connection), !ids.isEmpty else { return }
        guard ids.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { problem = "Telegram user IDs are numbers."; return }
        phase = .applying; problem = nil
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/messaging/telegram/onboarding/\(id)/apply", method: "POST",
                json: ["allowed_user_ids": ids, "profile": scope.profile],
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard (response as? HTTPURLResponse)?.statusCode == 200, object?["ok"] as? Bool == true else {
                phase = .ready
                problem = CocoHostDetail.message(data) ?? "Hermes did not save the Telegram setup. Try again."
                return
            }
            pairingID = nil
            phase = .done(object?["needs_restart"] as? Bool == true
                ? "Telegram is saved. Restart the messaging gateway on your Mac to connect it."
                : "Telegram is saved and messaging is restarting. Say hello to your bot in a few seconds.")
            await model.load(connection: connection)
        } catch {
            if scope.isCurrent(connection) {
                pairingID = nil
                phase = .done("Saving is unconfirmed. Check the Telegram channel's status.")
            }
        }
    }
}
