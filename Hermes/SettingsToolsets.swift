import SwiftUI

// MARK: - Toolsets

/// The toolsets page's data, cached outside the sheet
/// like the skills and connectors data.
@MainActor
final class ToolsetsStore: ObservableObject {
    @Published private(set) var rows: [Row] = []
    @Published private(set) var loadedScope: CocoSettingsScope?
    @Published private(set) var status: CocoSettingsReadStatus = .disconnected
    @Published private(set) var changing = false
    @Published private(set) var notice: String?
    private var ticket = UUID()
    var loaded: Bool { status == .ready }
    var failed: Bool { status == .failed || status == .unsupported }

    struct Row: Identifiable, Equatable {
        let name: String
        let label: String
        let description: String
        var enabled: Bool
        /// The host's own verdict that the toolset has the keys it needs; nil when not reported.
        let configured: Bool?
        var id: String { name }
    }

    private func read(connection: HermesConnection, scope: CocoSettingsScope) async throws -> [Row] {
        let (data, response) = try await connection.signedRequest(path: "api/tools/toolsets", query: scope.query, stored: scope.server)
        guard scope.isCurrent(connection), (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw HermesFailure.failure("Capability inventory unavailable.")
        }
        let object = try JSONSerialization.jsonObject(with: data)
        let list = (object as? [[String: Any]]) ?? (object as? [String: Any]).flatMap { dict in (dict["toolsets"] as? [[String: Any]]) ?? (dict["items"] as? [[String: Any]]) }
        guard let list else { throw HermesFailure.failure("Capability inventory unavailable.") }
        var result: [Row] = []
        for item in list {
            guard let name = (item["name"] as? String) ?? (item["id"] as? String), !name.isEmpty,
                  let enabled = item["enabled"] as? Bool, !result.contains(where: { $0.name == name }) else {
                throw HermesFailure.failure("Capability inventory is incomplete.")
            }
            let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
            result.append(Row(name: name, label: label, description: item["description"] as? String ?? "",
                              enabled: enabled, configured: item["configured"] as? Bool))
        }
        return result
    }

    func load(connection: HermesConnection, force: Bool = false) async {
        let current = CocoSettingsScope(connection)
        if loadedScope != current {
            ticket = UUID(); loadedScope = nil; rows = []; changing = false; notice = nil; status = .disconnected
        }
        guard let scope = current, !changing else { return }
        if status == .ready && loadedScope == scope && !force { return }
        let request = UUID(); ticket = request; loadedScope = scope; status = .loading
        notice = nil
        do {
            let result = try await read(connection: connection, scope: scope)
            guard ticket == request, scope.isCurrent(connection) else { return }
            rows = result; status = .ready
        } catch {
            if ticket == request, scope.isCurrent(connection) { rows = []; status = .failed }
        }
    }

    func toggle(_ row: Row, _ enabled: Bool, connection: HermesConnection, scope: CocoSettingsScope) {
        guard loadedScope == scope, scope.isCurrent(connection), status == .ready, !changing,
              scope.server.baseURL.scheme?.lowercased() == "https",
              rows.contains(row), row.enabled != enabled,
              let body = CocoCapabilityMutation.payload(name: row.name, enabled: enabled, profile: scope.profile, skill: false) else { return }
        let request = UUID(); ticket = request; changing = true; notice = nil
        Task {
            defer { if ticket == request { changing = false } }
            do {
                guard ticket == request, scope.isCurrent(connection) else { return }
                let fresh = try await read(connection: connection, scope: scope)
                guard ticket == request, scope.isCurrent(connection) else { return }
                guard fresh.contains(row) else {
                    rows = fresh; notice = "This tool changed on the Mac. Review it before trying again."; return
                }
                let (data, response) = try await connection.signedRequest(path: "api/tools/toolsets/" + row.name,
                    method: "PUT", json: body, query: scope.query, stored: scope.server, allowRelogin: false)
                guard ticket == request, scope.isCurrent(connection) else { return }
                let accepted = (response as? HTTPURLResponse)?.statusCode == 200 &&
                    ((try? JSONSerialization.jsonObject(with: data)).map {
                        CocoCapabilityMutation.receipt($0, name: row.name, enabled: enabled)
                    } ?? false)
                let refused = accepted ? nil : CocoHostDetail.message(data)
                let after = try await read(connection: connection, scope: scope)
                guard ticket == request, scope.isCurrent(connection) else { return }
                rows = after
                if !accepted || !after.contains(where: { $0.name == row.name && $0.enabled == enabled }) {
                    notice = refused.map { "Hermes did not change \(row.label): \($0)" }
                        ?? "Hermes did not confirm the change to \(row.label). The list shows what is saved now."
                }
            } catch {
                guard ticket == request, scope.isCurrent(connection) else { return }
                rows = []; status = .failed
                notice = "The change to \(row.label) is unconfirmed. Reload the list before trying again."
            }
        }
    }
}

/// Hermes' toolsets — the bundles of tools it can use —
/// with working switches and each toolset's provider setup.
struct ToolsetsView: View {
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var store: ToolsetsStore
    @Environment(\.dismiss) private var dismiss
    @State private var detail: ToolsetSelection?
    var onBack: (() -> Void)? = nil

    private struct ToolsetSelection: Identifiable {
        let row: ToolsetsStore.Row
        let scope: CocoSettingsScope
        var id: String { row.id }
    }

    var body: some View {
        CocoSettingsPage(title: "Tools", onBack: { if let onBack { onBack() } else { dismiss() } }) {
            if let scope = store.loadedScope, scope == CocoSettingsScope(connection), store.loaded {
                let https = scope.server.baseURL.scheme?.lowercased() == "https"
                CocoSettingsNote("Turn tool groups on or off for \(scope.profile). Tap a group to choose its provider and add keys.")
                CocoSettingsGroup {
                    if store.rows.isEmpty { CocoSettingsRow(title: "No tools reported by Hermes") }
                    ForEach(store.rows) { row in
                        CocoSettingsSwitchRow(
                            icon: Self.symbol(row.name), artwork: Self.artwork(row.name), title: row.label,
                            subtitle: Self.subtitle(row),
                            isOn: Binding(get: { row.enabled },
                                          set: { store.toggle(row, $0, connection: connection, scope: scope) }),
                            switchEnabled: !store.changing && https,
                            onOpen: { detail = ToolsetSelection(row: row, scope: scope) })
                        if row.id != store.rows.last?.id { CocoSettingsDivider(leading: 60) }
                    }
                }
                if let notice = store.notice { CocoSettingsNote(notice) }
                if !https { CocoSettingsNote("Changing tools needs an HTTPS connection to Hermes.") }
            } else {
                CocoSettingsStatusView(
                    status: CocoSettingsScope(connection) == nil ? .disconnected : (store.failed ? .failed : .loading),
                    retry: { Task { await store.load(connection: connection, force: true) } })
                if let notice = store.notice { CocoSettingsNote(notice) }
            }
        }
        .refreshable { await store.load(connection: connection, force: true) }
        .task(id: CocoSettingsScope(connection)) { await store.load(connection: connection) }
        .sheet(item: $detail, onDismiss: { Task { await store.load(connection: connection, force: true) } }) { selection in
            ToolsetDetailPage(row: selection.row, scope: selection.scope)
        }
    }

    static func artwork(_ name: String) -> String? {
        name == "x_search" ? "brand_x" : BrandIcon.asset(for: name)
    }

    static func symbol(_ name: String) -> String {
        switch name {
        case "web": "globe"
        case "browser": "macwindow"
        case "terminal": "terminal"
        case "file": "folder"
        case "code_execution": "chevron.left.forwardslash.chevron.right"
        case "vision": "eye"
        case "video": "play.rectangle"
        case "image_gen": "photo"
        case "video_gen": "film"
        case "tts": "speaker.wave.2"
        case "stt": "mic"
        case "skills": "puzzlepiece.extension"
        case "todo": "checklist"
        case "kanban": "rectangle.split.3x1"
        case "memory": "brain"
        case "session_search": "clock.arrow.circlepath"
        case "connections": "powerplug"
        case "clarify": "questionmark.bubble"
        case "delegation": "person.2"
        case "cronjob": "calendar.badge.clock"
        case "computer_use": "cursorarrow.rays"
        case "a2a": "arrow.left.arrow.right"
        case "mobile_device": "iphone"
        case "work_intent": "text.bubble"
        case "spotify": "music.note"
        default: "wrench.and.screwdriver"
        }
    }

    /// The host describes its own groups by listing function names. These say
    /// what a group is for; a group added later keeps its first sentence.
    static func summary(_ row: ToolsetsStore.Row) -> String {
        switch row.name {
        case "web": return "Look things up and read web pages"
        case "browser": return "Use websites: open, click, type and scroll"
        case "terminal": return "Run commands on your computer"
        case "file": return "Read, write and search files"
        case "code_execution": return "Write and run small programs"
        case "vision": return "Understand pictures"
        case "video": return "Understand videos"
        case "image_gen": return "Make pictures"
        case "video_gen": return "Make videos"
        case "x_search": return "Search posts on X"
        case "tts": return "Turn text into speech"
        case "stt": return "Turn voice messages into text"
        case "skills": return "Find, read and manage skills"
        case "todo": return "Keep a task list while working"
        case "kanban": return "Work from a task board"
        case "memory": return "Remember things between chats"
        case "session_search": return "Search past chats"
        case "connections": return "Use the accounts you connect"
        case "clarify": return "Ask you a question when something is unclear"
        case "delegation": return "Hand parts of a job to helpers"
        case "cronjob": return "Run jobs on a schedule"
        case "computer_use": return "Control apps on your computer"
        case "a2a": return "Exchange tasks with other agents"
        case "mobile_device": return "Use calendar, reminders and more on a paired phone"
        case "work_intent": return "Show what Hermes is working on"
        default: return plain(row.description)
        }
    }

    /// One readable sentence, or nothing when the text is written for developers.
    static func plain(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let first = line.components(separatedBy: ". ").first ?? line
        guard first.count <= 120, first.range(of: "[a-z]_[a-z]|[A-Z]_[A-Z]|://", options: .regularExpression) == nil else { return "" }
        return first
    }

    static func subtitle(_ row: ToolsetsStore.Row) -> String {
        var parts: [String] = []
        let text = summary(row)
        if !text.isEmpty { parts.append(text) }
        if row.enabled, row.configured == false { parts.append("Needs setup") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Toolset provider setup

/// GET /api/tools/toolsets/{name}/config, as the host reports it.
struct ToolsetConfig: Equatable {
    struct Key: Identifiable, Equatable {
        let key: String
        let prompt: String
        let isSet: Bool
        var id: String { key }
    }
    struct Provider: Identifiable, Equatable {
        let name: String
        let tag: String
        let keys: [Key]
        let active: Bool
        let status: String
        var id: String { name }
    }
    let hasCategory: Bool
    let providers: [Provider]
    let activeProvider: String?

    static func parse(_ object: Any) -> ToolsetConfig? {
        guard let object = object as? [String: Any], let hasCategory = object["has_category"] as? Bool else { return nil }
        let providers = (object["providers"] as? [[String: Any]] ?? []).compactMap { row -> Provider? in
            guard let name = row["name"] as? String, !name.isEmpty else { return nil }
            let keys = (row["env_vars"] as? [[String: Any]] ?? []).compactMap { env -> Key? in
                guard let key = env["key"] as? String, !key.isEmpty, let isSet = env["is_set"] as? Bool else { return nil }
                return Key(key: key, prompt: (env["prompt"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? key, isSet: isSet)
            }
            return Provider(name: name, tag: row["tag"] as? String ?? "", keys: keys,
                            active: row["is_active"] as? Bool ?? false, status: row["status"] as? String ?? "")
        }
        return ToolsetConfig(hasCategory: hasCategory, providers: providers,
                             activeProvider: object["active_provider"] as? String)
    }

    static func statusLabel(_ status: String) -> String {
        switch status {
        case "ready": "Ready"
        case "needs_keys": "Needs a key"
        case "needs_auth": "Needs Nous sign-in on the Mac"
        case "needs_setup": "Needs setup on the Mac"
        default: ""
        }
    }
}

private struct ToolsetDetailPage: View {
    let row: ToolsetsStore.Row
    let scope: CocoSettingsScope
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var config: ToolsetConfig?
    @State private var status: CocoSettingsReadStatus = .loading
    @State private var drafts: [String: String] = [:]
    @State private var busy = false
    @State private var notice: String?

    private var current: Bool { scope.isCurrent(connection) }
    private var https: Bool { scope.server.baseURL.scheme?.lowercased() == "https" }

    var body: some View {
        CocoSettingsPage(title: row.label, onBack: { dismiss() }) {
            CocoSettingsIntro(icon: ToolsetsView.symbol(row.name), artwork: ToolsetsView.artwork(row.name), title: row.label,
                              text: ToolsetsView.summary(row).isEmpty ? "A group of tools Hermes can use." : ToolsetsView.summary(row) + ".")
            if !current {
                CocoSettingsNote("The connection or profile changed. Close this page.")
            } else if let config, status == .ready {
                content(config)
            } else {
                CocoSettingsStatusView(status: status, retry: { Task { await load() } })
            }
            if let notice { CocoSettingsNote(notice) }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .interactiveDismissDisabled(busy)
        .scrollDismissesKeyboard(.interactively)
        .task { await load() }
    }

    @ViewBuilder private func content(_ config: ToolsetConfig) -> some View {
        if !config.hasCategory || config.providers.isEmpty {
            CocoSettingsNote("This tool group has nothing to set up. Use its switch on the Tools page.")
        } else {
            CocoSettingsGroup(title: "Provider") {
                ForEach(config.providers) { provider in
                    Button { select(provider, in: config) } label: {
                        HStack(spacing: 14) {
                            if let artwork = BrandIcon.provider(provider.name) {
                                BrandTile(asset: artwork, size: 28)
                            } else {
                                Image(systemName: ToolsetsView.symbol(row.name))
                                    .font(.system(size: 21, weight: .regular)).frame(width: 28)
                                    .accessibilityHidden(true)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(provider.name).font(.body).foregroundStyle(Color.primary)
                                let detail = [provider.tag, ToolsetConfig.statusLabel(provider.status)]
                                    .filter { !$0.isEmpty }.joined(separator: " · ")
                                if !detail.isEmpty {
                                    Text(detail).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            if provider.active {
                                Image(systemName: "checkmark").font(.body.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .systemBlue))
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 20).padding(.vertical, 12)
                        .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || !https || provider.active)
                    .accessibilityAddTraits(provider.active ? .isSelected : [])
                    if provider.id != config.providers.last?.id { CocoSettingsDivider(leading: 62) }
                }
            }
            if let active = config.providers.first(where: \.active), !active.keys.isEmpty {
                CocoSettingsGroup(title: "Keys for \(active.name)") {
                    ForEach(active.keys) { key in
                        CocoSettingsLabeledField(title: key.prompt,
                                                 placeholder: key.isSet ? "Saved" : "Not set",
                                                 text: Binding(get: { drafts[key.key] ?? "" },
                                                               set: { drafts[key.key] = $0 }),
                                                 secure: true)
                        if key.id != active.keys.last?.id { CocoSettingsDivider() }
                    }
                }
                CocoSettingsNote("Keys are saved on the Mac for \(scope.profile) and are never shown again. Leave a field empty to keep the saved key.")
                CocoSettingsButton(title: "Save keys", busyTitle: "Saving…", busy: busy,
                                   enabled: https && active.keys.contains { !(drafts[$0.key] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }) {
                    save(active.keys)
                }
            }
            if !https { CocoSettingsNote("Changing providers or keys needs an HTTPS connection to Hermes.") }
        }
    }

    private func read() async throws -> ToolsetConfig {
        let (data, response) = try await connection.signedRequest(path: "api/tools/toolsets/\(row.name)/config",
                                                                  query: scope.query, stored: scope.server)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let parsed = ToolsetConfig.parse(try JSONSerialization.jsonObject(with: data)) else {
            throw HermesFailure.failure(code == 404 ? "unsupported" : "failed")
        }
        return parsed
    }

    private func load() async {
        guard current else { return }
        status = .loading
        do {
            let parsed = try await read()
            guard current else { return }
            config = parsed; status = .ready
        } catch {
            guard current else { return }
            config = nil
            status = (error as? HermesFailure)?.message == "unsupported" ? .unsupported : .failed
        }
    }

    private func select(_ provider: ToolsetConfig.Provider, in config: ToolsetConfig) {
        guard !busy, https, current else { return }
        busy = true; notice = nil
        Task {
            defer { busy = false }
            do {
                let (data, response) = try await connection.signedRequest(
                    path: "api/tools/toolsets/\(row.name)/provider", method: "PUT",
                    json: ["provider": provider.name, "profile": scope.profile],
                    query: scope.query, stored: scope.server, allowRelogin: false)
                guard current else { return }
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let accepted = (response as? HTTPURLResponse)?.statusCode == 200 && object?["ok"] as? Bool == true
                let after = try await read()
                guard current else { return }
                self.config = after; status = .ready
                if !accepted {
                    notice = CocoHostDetail.message(data).map { "Hermes did not switch providers: \($0)" }
                        ?? "Hermes did not confirm the provider change. The page shows what is saved now."
                } else if after.activeProvider != provider.name {
                    notice = "Hermes saved the choice, but \(provider.name) is not active yet. It may need a key or setup on the Mac."
                } else if object?["needs_nous_auth"] as? Bool == true {
                    notice = "\(provider.name) needs a Nous account with access to this feature. Sign in on the Mac."
                }
            } catch {
                guard current else { return }
                notice = "The provider change is unconfirmed. Reopen this page to check."
                await load()
            }
        }
    }

    private func save(_ keys: [ToolsetConfig.Key]) {
        guard !busy, https, current else { return }
        var env: [String: String] = [:]
        for key in keys {
            let value = (drafts[key.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { env[key.key] = value }
        }
        guard !env.isEmpty else { return }
        busy = true; notice = nil
        Task {
            defer { busy = false }
            do {
                let (data, response) = try await connection.signedRequest(
                    path: "api/tools/toolsets/\(row.name)/env", method: "PUT",
                    json: ["env": env, "profile": scope.profile],
                    query: scope.query, stored: scope.server, allowRelogin: false)
                guard current else { return }
                drafts = [:]
                let accepted = (response as? HTTPURLResponse)?.statusCode == 200
                let after = try await read()
                guard current else { return }
                self.config = after; status = .ready
                let savedNow = after.providers.flatMap(\.keys).filter { env[$0.key] != nil }
                if !accepted {
                    notice = CocoHostDetail.message(data).map { "Hermes did not save the keys: \($0)" }
                        ?? "Hermes did not confirm the keys were saved."
                } else if savedNow.allSatisfy(\.isSet), !savedNow.isEmpty {
                    notice = "Saved on the Mac."
                } else {
                    notice = "Hermes answered, but not every key reads back as saved."
                }
            } catch {
                guard current else { return }
                drafts = [:]
                notice = "Saving the keys is unconfirmed. Reopen this page to check."
                await load()
            }
        }
    }
}
