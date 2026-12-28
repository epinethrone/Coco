import SwiftUI

// MARK: - Skills

/// The skills page's data, held outside the sheet
/// (owned by the root view): reopening the page shows
/// the cached list at once; a pull refreshes it.

// A provider's display label is not a protocol identifier.
enum CocoSettingsModelCatalog {
    static func providerID(_ row: [String: Any]) -> String? {
        guard let id = (row["slug"] as? String) ?? (row["id"] as? String) ?? (row["provider"] as? String),
              !id.isEmpty, id.count <= 256, id.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return id
    }
}

// Both capability endpoints accept profile in the query and body. Never
// derive either from a connection that has changed since the row was shown.
enum CocoCapabilityMutation {
    static func payload(name: String, enabled: Bool, profile: String, skill: Bool) -> [String: Any]? {
        guard !profile.isEmpty, !name.isEmpty, name.count <= 512,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        if !skill && name.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]*$", options: .regularExpression) == nil { return nil }
        var body: [String: Any] = ["enabled": enabled, "profile": profile]
        if skill { body["name"] = name }
        return body
    }

    static func receipt(_ object: Any, name: String, enabled: Bool) -> Bool {
        guard let row = object as? [String: Any] else { return false }
        return row["ok"] as? Bool == true && row["name"] as? String == name && row["enabled"] as? Bool == enabled
    }
}

@MainActor
final class SkillsStore: ObservableObject {
    @Published private(set) var rows: [SkillRow] = []
    @Published private(set) var loadedScope: CocoSettingsScope?
    @Published private(set) var status: CocoSettingsReadStatus = .disconnected
    @Published private(set) var changing = false
    @Published private(set) var notice: String?
    private var ticket = UUID()
    enum LoadState { case idle, loading, failed, loaded }
    var state: LoadState {
        switch status { case .ready: .loaded; case .loading: .loading; case .failed, .unsupported: .failed; default: .idle }
    }

    struct SkillRow: Identifiable, Equatable {
        let name: String
        let description: String
        var category: String? = nil
        var enabled: Bool
        var id: String { name }
    }

    private func read(connection: HermesConnection, scope: CocoSettingsScope) async throws -> [SkillRow] {
        let (data, response) = try await connection.signedRequest(path: "api/skills", query: scope.query, stored: scope.server)
        guard scope.isCurrent(connection), (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw HermesFailure.failure("Capability inventory unavailable.")
        }
        let object = try JSONSerialization.jsonObject(with: data)
        let list = (object as? [[String: Any]]) ?? (object as? [String: Any]).flatMap { dict in dict["skills"] as? [[String: Any]] }
        guard let list else { throw HermesFailure.failure("Capability inventory unavailable.") }
        var result: [SkillRow] = []
        for item in list {
            guard let name = item["name"] as? String, !name.isEmpty,
                  let enabled = item["enabled"] as? Bool, !result.contains(where: { $0.name == name }) else {
                throw HermesFailure.failure("Capability inventory is incomplete.")
            }
            result.append(SkillRow(name: name, description: item["description"] as? String ?? "",
                                   category: item["category"] as? String, enabled: enabled))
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
        rows = []; notice = nil
        do {
            let result = try await read(connection: connection, scope: scope)
            guard ticket == request, scope.isCurrent(connection) else { return }
            rows = result; status = .ready
        } catch {
            if ticket == request, scope.isCurrent(connection) { status = .failed }
        }
    }

    func toggle(_ row: SkillRow, _ enabled: Bool, connection: HermesConnection, scope: CocoSettingsScope) {
        guard loadedScope == scope, scope.isCurrent(connection), status == .ready, !changing,
              scope.server.baseURL.scheme?.lowercased() == "https",
              rows.contains(row), row.enabled != enabled,
              let body = CocoCapabilityMutation.payload(name: row.name, enabled: enabled, profile: scope.profile, skill: true) else { return }
        let request = UUID(); ticket = request; changing = true; notice = nil
        Task {
            defer { if ticket == request { changing = false } }
            do {
                guard ticket == request, scope.isCurrent(connection) else { return }
                let fresh = try await read(connection: connection, scope: scope)
                guard ticket == request, scope.isCurrent(connection) else { return }
                guard fresh.contains(row) else {
                    rows = fresh; notice = "This skill changed on the Mac. Review it before trying again."; return
                }
                let (data, response) = try await connection.signedRequest(path: "api/skills/toggle",
                    method: "PUT", json: body, query: scope.query, stored: scope.server, allowRelogin: false)
                guard ticket == request, scope.isCurrent(connection) else { return }
                let accepted = (response as? HTTPURLResponse)?.statusCode == 200 &&
                    ((try? JSONSerialization.jsonObject(with: data)).map {
                        CocoCapabilityMutation.receipt($0, name: row.name, enabled: enabled)
                    } ?? false)
                let after = try await read(connection: connection, scope: scope)
                guard ticket == request, scope.isCurrent(connection) else { return }
                rows = after
                if !accepted || !after.contains(where: { $0.name == row.name && $0.enabled == enabled }) {
                    notice = "Hermes did not confirm the change to \(row.name). The list shows what is saved now."
                }
            } catch {
                guard ticket == request, scope.isCurrent(connection) else { return }
                rows = []; status = .failed
                notice = "The change to \(row.name) is unconfirmed. Reload the list before trying again."
            }
        }
    }
}

/// Hermes' skills as their own page: search, the real
/// list from the host with working on/off switches, and
/// each skill's text a tap away.
struct SkillsView: View {
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var store: SkillsStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var viewer: SkillSelection?
    @State private var hub: HubSelection?
    private struct SkillSelection: Identifiable {
        let skill: SkillsStore.SkillRow
        let scope: CocoSettingsScope
        var id: String { skill.id }
    }
    private struct HubSelection: Identifiable {
        let id = UUID()
        let scope: CocoSettingsScope
    }
    var onBack: (() -> Void)? = nil

    private var filtered: [SkillsStore.SkillRow] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return store.rows }
        return store.rows.filter {
            $0.name.localizedCaseInsensitiveContains(needle) || $0.description.localizedCaseInsensitiveContains(needle)
        }
    }

    var body: some View {
        CocoSettingsPage(title: "Skills", onBack: { if let onBack { onBack() } else { dismiss() } },
                         onAdd: CocoSettingsScope(connection).map { scope in { hub = HubSelection(scope: scope) } }) {
            if let scope = store.loadedScope, scope == CocoSettingsScope(connection), store.state == .loaded {
                let https = scope.server.baseURL.scheme?.lowercased() == "https"
                CocoSettingsSearchField(placeholder: "Search skills", text: $query)
                CocoSettingsNote("\(store.rows.count) skills on the Mac, \(store.rows.filter(\.enabled).count) turned on. Tap a skill to read it. Use + to find new skills.")
                CocoSettingsGroup {
                    if filtered.isEmpty {
                        CocoSettingsRow(title: query.isEmpty ? "No skills on this profile" : "No skills match your search")
                    }
                    ForEach(filtered) { skill in
                        CocoSettingsSwitchRow(
                            icon: BrandIcon.skillSymbol(for: skill.name, category: skill.category),
                            artwork: BrandIcon.skillAsset(for: skill.name), title: skill.name, subtitle: skill.description,
                            isOn: Binding(get: { skill.enabled },
                                          set: { store.toggle(skill, $0, connection: connection, scope: scope) }),
                            switchEnabled: !store.changing && https,
                            onOpen: { viewer = SkillSelection(skill: skill, scope: scope) })
                        if skill.id != filtered.last?.id { CocoSettingsDivider(leading: 60) }
                    }
                }
                if let notice = store.notice { CocoSettingsNote(notice) }
                if !https { CocoSettingsNote("Turning skills on or off needs an HTTPS connection to Hermes.") }
            } else {
                CocoSettingsStatusView(
                    status: CocoSettingsScope(connection) == nil ? .disconnected : (store.state == .failed ? .failed : .loading),
                    retry: { Task { await store.load(connection: connection, force: true) } })
                if let notice = store.notice { CocoSettingsNote(notice) }
            }
        }
        .refreshable { await store.load(connection: connection, force: true) }
        .sheet(item: $viewer) { request in
            SkillContentView(name: request.skill.name, scope: request.scope)
        }
        .sheet(item: $hub) { request in
            SkillHubView(scope: request.scope)
        }
        .task(id: CocoSettingsScope(connection)) {
            await store.load(connection: connection)
        }
    }
}


/// The model picker: the host's own options, grouped
/// by provider. Picking one writes the main model
/// assignment on the Mac — it applies to new chats,
/// and the sheet says so.
struct ModelPickerView: View {
    let onPick: (String, String) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var groups: [(provider: String, models: [String])] = []
    @State private var names: [String: String] = [:]
    @State private var expanded: String?
    @State private var saved: (provider: String, model: String)?
    @State private var failed = false
    @State private var saving = false
    @State private var loadedScope: CocoSettingsScope?
    @State private var problem: String?
    @State private var confirmation: ModelConfirmation?

    private struct ModelConfirmation: Identifiable {
        let id = UUID()
        let model: String
        let provider: String
        let message: String
        let scope: CocoSettingsScope
    }

    var body: some View {
        CocoSettingsPage(title: "Default model", onBack: { dismiss() }) {
            if !groups.isEmpty && loadedScope == CocoSettingsScope(connection) {
                CocoSettingsNote("A new model applies to new chats. This chat keeps the model it started with.")
                if let problem { CocoSettingsNote(problem) }
                ForEach(groups, id: \.provider) { group in
                    CocoSettingsGroup {
                        let open = expanded == group.provider
                        CocoSettingsRow(icon: "cpu", artwork: BrandIcon.provider(group.provider, names[group.provider]),
                                        title: names[group.provider] ?? group.provider,
                                        trailing: "\(group.models.count)", opens: false,
                                        action: { expanded = open ? nil : group.provider })
                            .accessibilityValue(open ? "Expanded" : "Collapsed")
                        if open {
                            ForEach(group.models, id: \.self) { model in
                                CocoSettingsDivider()
                                let selected = saved?.provider == group.provider && saved?.model == model
                                CocoSettingsRow(title: model, trailing: selected ? "Current" : nil, opens: false,
                                                action: saving || selected ? nil : {
                                                    Task { await pick(model: model, provider: group.provider) }
                                                })
                                    .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                    }
                }
            } else {
                CocoSettingsStatusView(status: CocoSettingsScope(connection) == nil ? .disconnected : (failed ? .failed : .loading),
                                       retry: { Task { await load() } })
            }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .interactiveDismissDisabled(saving)
        .task(id: CocoSettingsScope(connection)) { await load() }
        .alert("Confirm model change", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { request in
            Button("Continue") {
                confirmation = nil
                guard request.scope.isCurrent(connection) else { return }
                Task { await pick(model: request.model, provider: request.provider, confirmed: true, expectedScope: request.scope) }
            }
            Button("Cancel", role: .cancel) { confirmation = nil }
        } message: { request in Text(request.message) }
    }

    private func load() async {
        groups = []; loadedScope = nil; failed = false; problem = nil; confirmation = nil
        guard let scope = CocoSettingsScope(connection) else { return }
        do {
            let (data, response) = try await connection.signedRequest(
                path: "api/model/options", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                failed = true
                return
            }
            var parsed: [(String, [String])] = []
            var titles: [String: String] = [:]
            var current: String?
            if let providers = object["providers"] as? [[String: Any]] {
                for provider in providers {
                    guard let name = CocoSettingsModelCatalog.providerID(provider) else { continue }
                    var models: [String] = []
                    if let list = provider["models"] as? [[String: Any]] {
                        models = list.compactMap { ($0["id"] as? String) ?? ($0["model"] as? String) ?? ($0["name"] as? String) }
                    } else if let list = provider["models"] as? [String] {
                        models = list
                    }
                    if !name.isEmpty && !models.isEmpty {
                        parsed.append((name, models))
                        titles[name] = provider["name"] as? String
                        if provider["is_current"] as? Bool == true { current = name }
                    }
                }
            } else if let models = object["models"] as? [[String: Any]] {
                var byProvider: [String: [String]] = [:]
                for model in models {
                    let provider = (model["provider"] as? String) ?? "Other"
                    let id = (model["id"] as? String) ?? (model["model"] as? String) ?? (model["name"] as? String) ?? ""
                    if !id.isEmpty { byProvider[provider, default: []].append(id) }
                }
                parsed = byProvider.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
            }
            if parsed.isEmpty { failed = true } else {
                names = titles; expanded = current
                saved = current.flatMap { provider in (object["model"] as? String).map { (provider, $0) } }
                groups = parsed; loadedScope = scope
            }
        } catch {
            if scope.isCurrent(connection) { failed = true }
        }
    }

    private func pick(model: String, provider: String, confirmed: Bool = false,
                      expectedScope: CocoSettingsScope? = nil) async {
        guard !saving, let scope = loadedScope, scope.isCurrent(connection),
              expectedScope == nil || expectedScope == scope,
              groups.contains(where: { $0.provider == provider && $0.models.contains(model) }) else { return }
        saving = true; problem = nil
        defer { saving = false }
        do {
            var body: [String: Any] = ["scope": "main", "provider": provider, "model": model]
            if confirmed { body["confirm_expensive_model"] = true }
            let (data, response) = try await connection.signedRequest(
                path: "api/model/set", method: "POST", json: body,
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                problem = "Hermes did not confirm the change. Check the current model before trying again."
                return
            }
            if object["confirm_required"] as? Bool == true, !confirmed {
                let message = (object["confirm_message"] as? String) ?? "Hermes requires confirmation before changing this model."
                confirmation = ModelConfirmation(model: model, provider: provider,
                                                 message: String(message.prefix(2000)), scope: scope)
                return
            }
            guard object["ok"] as? Bool == true else {
                problem = "Hermes did not confirm the change. Check the current model before trying again."
                return
            }
            let (readData, readResponse) = try await connection.signedRequest(
                path: "api/model/info", query: scope.query, stored: scope.server)
            guard scope.isCurrent(connection) else { return }
            guard (readResponse as? HTTPURLResponse)?.statusCode == 200,
                  let info = try JSONSerialization.jsonObject(with: readData) as? [String: Any],
                  ((info["model"] as? String) ?? (info["model_name"] as? String) ?? (info["name"] as? String)) == model,
                  info["provider"] as? String == provider else {
                problem = "The change was received, but the saved model could not be verified. Close and reopen Agent settings to check."
                return
            }
            onPick(model, provider)
            dismiss()
        } catch {
            if scope.isCurrent(connection) {
                problem = "The outcome is unconfirmed. Close and reopen Agent settings to check the saved model."
            }
        }
    }
}
