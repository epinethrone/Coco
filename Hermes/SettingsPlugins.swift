import SwiftUI

// MARK: - Plugins and MCP diagnostics
//
// Native capability management for the selected profile. All state comes from
// `CapabilityInventoryStore`; nothing here is optimistic. Toggles show the
// host's read-back value, every write is confirmed by an independent read, and
// ambiguous writes are reported instead of being retried.

struct PluginsSettingsView: View {
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @StateObject private var store = CapabilityInventoryStore()
    @State private var pluginDetail: String?
    @State private var consent: CapabilityConsentContext?
    @State private var showRepository = false
    @State private var notice: String?
    @State private var reload = UUID()
    @State private var previewing: String?

    private struct ReadKey: Equatable {
        let scope: CapabilityScope?
        let reload: UUID
    }

    private var scope: CapabilityScope? { CapabilityScope(connection) }

    var body: some View {
        CocoSettingsPage(title: "Plugins", onBack: onBack) {
            content
        }
        .task(id: ReadKey(scope: scope, reload: reload)) {
            store.bind(HermesCapabilityTransport(connection: connection))
            await store.load(force: true)
        }
        .onChange(of: scope) { _, _ in
            pluginDetail = nil; consent = nil; showRepository = false; notice = nil
        }
        .onDisappear { store.close() }
        .sheet(item: Binding(get: { pluginDetail.map(SheetID.init) }, set: { pluginDetail = $0?.id })) { item in
            PluginDetailSheet(key: item.id, store: store) { message in notice = message }
        }
        .sheet(item: $consent) { context in
            CapabilityConsentSheet(context: context, store: store) { message in
                consent = nil
                notice = message
            }
        }
        .sheet(isPresented: $showRepository) {
            PluginRepositorySheet(store: store) { preview in
                showRepository = false
                consent = CapabilityConsentContext(subject: .install(preview))
            }
        }
    }

    private struct SheetID: Identifiable { let id: String }

    @ViewBuilder private var content: some View {
        if scope == nil {
            CocoSettingsStatusView(status: .disconnected)
        } else if let snapshot = store.snapshot, snapshot.scope == scope {
            pluginSection(snapshot)
            if snapshot.restartRequired {
                CocoSettingsNote("Restart Hermes on your Mac to finish applying plugin changes.")
            }
            if snapshot.pluginStatus == .ready {
                availableSection(snapshot)
            }
            CocoSettingsNote("Plugins apply to the \(snapshot.scope.profile) profile. Your own tool servers are in Connectors, under Custom connectors.")
        } else {
            CocoSettingsStatusView(status: store.phase == .failed ? .failed : .loading, retry: { reload = UUID() })
        }
        if let notice { CocoSettingsNote(notice) }
    }

    @ViewBuilder private func pluginSection(_ snapshot: CapabilitySnapshot) -> some View {
        switch snapshot.pluginStatus {
        case .ready:
            CocoSettingsGroup(title: "Installed") {
                if snapshot.plugins.isEmpty {
                    CocoSettingsRow(title: "No plugins installed")
                }
                ForEach(snapshot.plugins) { record in
                    CocoSettingsRow(icon: "puzzlepiece", artwork: BrandIcon.provider(record.name), title: record.name, subtitle: Self.subtitle(record),
                                    action: { pluginDetail = record.key ?? record.name })
                    .accessibilityHint("Shows details and actions")
                    if record.id != snapshot.plugins.last?.id { CocoSettingsDivider(leading: 62) }
                }
            }
        case .unsupported:
            CocoSettingsNote("Plugin management is not available on the connected Hermes version.")
        case .failed, .unknown:
            CocoSettingsStatusView(status: .failed, retry: { reload = UUID() })
        }
    }

    @ViewBuilder private func availableSection(_ snapshot: CapabilitySnapshot) -> some View {
        CocoSettingsGroup(title: "Available") {
            if snapshot.catalogStatus == .ready {
                ForEach(snapshot.available) { entry in
                    CocoSettingsRow(icon: "shippingbox", artwork: BrandIcon.provider(entry.name), title: entry.name,
                                    subtitle: previewing == entry.id ? "Checking the catalog…" : entry.summary,
                                    action: store.inFlight == nil && previewing == nil ? { preview(entry) } : nil)
                    .accessibilityHint("Review provenance and requested access before installing")
                    CocoSettingsDivider(leading: 62)
                }
            }
            CocoSettingsRow(icon: "link", title: "Install from repository",
                            action: store.inFlight == nil ? { showRepository = true } : nil)
        }
        if snapshot.catalogStatus == .unsupported {
            CocoSettingsNote("The curated plugin catalog is not available on the connected Hermes version.")
        } else if snapshot.catalogStatus == .failed {
            CocoSettingsNote("Could not load the plugin catalog.")
        }
    }

    private func preview(_ entry: CapabilityRecord) {
        previewing = entry.id
        Task {
            let result = await store.previewCatalogInstall(entry)
            previewing = nil
            switch result {
            case .success(let preview): consent = CapabilityConsentContext(subject: .install(preview))
            case .failure(let outcome): notice = outcome.message
            }
        }
    }

    static func subtitle(_ record: CapabilityRecord) -> String {
        var parts: [String] = []
        if let version = record.version { parts.append(version) }
        if let enabled = record.enabled { parts.append(enabled ? "On" : "Off") }
        if record.restartRequired { parts.append("Restart required") }
        if record.updateTarget != nil { parts.append("Update available") }
        if case .incompatible = record.compatibility { parts.append("Not compatible") }
        if record.isReadOnly { parts.append("Read only") }
        return parts.joined(separator: " · ")
    }

    /// Where a tool server runs, instead of the protocol it speaks.
}

// MARK: - Consent

struct CapabilityConsentContext: Identifiable {
    enum Subject { case install(CapabilityInstallPreview), update(CapabilityRecord) }
    let id = UUID()
    let subject: Subject
    var question: CapabilityConsentRequest?
    var grant = CapabilityConsentGrant()
}

/// Explicit, informed consent before any install or update: who published it,
/// the exact commit, and what access it asks for. Follow-up questions from the
/// host (widened access, a caution scan) are asked once each.
struct CapabilityConsentSheet: View {
    @State var context: CapabilityConsentContext
    @ObservedObject var store: CapabilityInventoryStore
    let onFinish: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var problem: String?

    private var title: String {
        switch context.subject {
        case .install: "Review before installing"
        case .update: "Review before updating"
        }
    }

    private var name: String {
        switch context.subject {
        case .install(let preview): preview.name
        case .update(let record): record.name
        }
    }

    private var provenance: CapabilityProvenance {
        switch context.subject {
        case .install(let preview): preview.provenance
        case .update(let record): record.provenance
        }
    }

    private var access: [String] {
        switch context.subject {
        case .install(let preview): preview.declaredAccess
        case .update(let record): record.declaredAccess
        }
    }

    private var confirmTitle: String {
        if context.question?.reason == .cautionScan { return "Continue despite the warning" }
        switch context.subject {
        case .install: return context.question == nil ? "Install" : "Allow and install"
        case .update: return context.question == nil ? "Update" : "Allow and update"
        }
    }

    var body: some View {
        CocoSettingsPage(title: title, onBack: { if !busy { dismiss() } }) {
            CocoSettingsGroup(title: name) {
                row("Source", provenance.source ?? "Not reported")
                CocoSettingsDivider()
                row("Repository", provenance.repository ?? "Not reported")
                CocoSettingsDivider()
                row("Commit", provenance.shortSHA ?? "Not reported")
                if let tier = provenance.tier {
                    CocoSettingsDivider()
                    row("Catalog tier", tier)
                }
                if case .update(let record) = context.subject {
                    CocoSettingsDivider()
                    row("Current version", record.version ?? "Not reported")
                    CocoSettingsDivider()
                    row("Update", record.updateTarget ?? "Not reported")
                }
            }
            if case .install(let preview) = context.subject {
                if preview.insecure {
                    CocoSettingsNote("Hermes marked this source as insecure. Only continue if you trust it.")
                }
                if !preview.components.isEmpty {
                    list("Includes", preview.components)
                }
                if !preview.warnings.isEmpty {
                    list("Warnings", preview.warnings)
                }
            }
            if let question = context.question {
                list(question.reason == .capabilities ? "New access requested" : "Security scan findings",
                     question.lines.isEmpty ? ["Hermes did not list details."] : question.lines)
                CocoSettingsNote(question.reason == .capabilities
                                 ? "This plugin asks for more access than before. Allow it only if you expect this."
                                 : "The security scan found something that needs your review.")
            } else {
                list("Requested access", access.isEmpty ? ["None declared so far. If the plugin asks for access, Coco will ask you again."] : access)
                CocoSettingsNote("Installing runs code from this source on your Mac. Hermes checks the exact commit shown above.")
            }
            CocoSettingsGroup {
                Button { confirm() } label: {
                    HStack {
                        Text(confirmTitle)
                            .foregroundStyle(context.question?.reason == .cautionScan ? Color.red : Color(uiColor: .systemBlue))
                        Spacer()
                        if busy { ProgressView() }
                    }
                    .padding(.horizontal, 20).frame(minHeight: 56).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy || store.inFlight != nil)
                CocoSettingsDivider()
                CocoSettingsRow(title: "Cancel", action: busy ? nil : { onFinish(nil); dismiss() })
            }
            if let problem { CocoSettingsNote(problem) }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .interactiveDismissDisabled(busy)
    }

    private func row(_ label: String, _ value: String) -> some View {
        CocoSettingsRow(title: label, trailing: value)
    }

    private func list(_ title: String, _ lines: [String]) -> some View {
        CocoSettingsGroup(title: title) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line).font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if index < lines.count - 1 { CocoSettingsDivider() }
            }
        }
    }

    private func confirm() {
        guard !busy else { return }
        if let question = context.question {
            switch question.reason {
            case .capabilities:
                context.grant.acceptCapabilities = true
                context.grant.capabilitySHA = question.sha
                context.grant.capabilityHash = question.hash
            case .cautionScan:
                context.grant.acceptCautionScan = true
            }
        }
        let grant = context.grant == CapabilityConsentGrant() ? nil : context.grant
        busy = true; problem = nil
        Task {
            let outcome: CapabilityOutcome
            switch context.subject {
            case .install(let preview): outcome = await store.install(preview, grant: grant)
            case .update(let record): outcome = await store.updatePlugin(record, grant: grant)
            }
            busy = false
            switch outcome {
            case .needsConsent(let request):
                context.question = request
            case .busy:
                problem = outcome.message
            default:
                onFinish(Self.describe(outcome))
                dismiss()
            }
        }
    }

    static func describe(_ outcome: CapabilityOutcome) -> String? {
        guard case .confirmed(let receipt) = outcome else { return outcome.message }
        var parts = [outcome.message].compactMap { $0 }
        parts += receipt.activation
        parts += receipt.notes
        return parts.joined(separator: " ")
    }
}

// MARK: - Repository install

struct PluginRepositorySheet: View {
    @ObservedObject var store: CapabilityInventoryStore
    let onPreview: (CapabilityInstallPreview) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var identifier = ""
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        CocoSettingsPage(title: "Install from repository", onBack: { if !busy { dismiss() } }) {
            CocoSettingsGroup {
                CocoSettingsField(placeholder: "owner/repository or Git address", text: $identifier, keyboard: .URL)
                    .accessibilityLabel("Repository")
            }
            CocoSettingsNote("Hermes checks the repository first. Nothing is installed until you review where it comes from and what it can access.")
            CocoSettingsButton(title: "Check repository", busyTitle: "Checking…", busy: busy,
                               enabled: !identifier.trimmingCharacters(in: .whitespaces).isEmpty) { inspect() }
            if let problem { CocoSettingsNote(problem) }
        }
        .presentationBackground(CocoSettingsStyle.page)
    }

    private func inspect() {
        busy = true; problem = nil
        Task {
            let result = await store.previewRepositoryInstall(identifier)
            busy = false
            switch result {
            case .success(let preview): onPreview(preview)
            case .failure(let outcome): problem = outcome.message
            }
        }
    }
}

// MARK: - Plugin detail

struct PluginDetailSheet: View {
    let key: String
    @ObservedObject var store: CapabilityInventoryStore
    let onNotice: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: [String: String] = [:]
    @State private var confirmRemove = false
    @State private var consent: CapabilityConsentContext?
    @State private var message: String?

    private var record: CapabilityRecord? {
        store.snapshot?.plugins.first { ($0.key ?? $0.name) == key }
    }
    private var idle: Bool { store.inFlight == nil }

    var body: some View {
        CocoSettingsPage(title: record?.name ?? "Plugin", onBack: { dismiss() }) {
            if let record {
                details(record)
            } else {
                CocoSettingsNote("This plugin is no longer installed on this profile.")
            }
            if let message { CocoSettingsNote(message) }
        }
        .presentationBackground(CocoSettingsStyle.page)
        .sheet(item: $consent) { context in
            CapabilityConsentSheet(context: context, store: store) { text in
                consent = nil
                message = text
            }
        }
        .confirmationDialog("Remove this plugin?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { remove() }
        } message: {
            Text("Hermes deletes the plugin from this profile. If it supplied the active memory provider, that provider is turned off.")
        }
    }

    @ViewBuilder private func details(_ record: CapabilityRecord) -> some View {
        CocoSettingsGroup {
            if let enabled = record.enabled, !record.isReadOnly {
                CocoSettingsToggle(title: "Turned on", isOn: Binding(get: { enabled }, set: { value in toggle(record, value) }))
                    .disabled(!idle)
                    .accessibilityHint("Turns the plugin on or off for this profile")
            } else {
                CocoSettingsRow(title: "Status", trailing: record.enabled.map { $0 ? "On" : "Off" } ?? "Not reported")
            }
            CocoSettingsDivider()
            CocoSettingsRow(title: "Version", trailing: record.version ?? "Not reported")
            CocoSettingsDivider()
            CocoSettingsRow(title: "Compatibility", trailing: record.compatibility.label)
            CocoSettingsDivider()
            CocoSettingsRow(title: "Security scan", trailing: record.scanVerdict ?? "Not reported")
            if record.restartRequired {
                CocoSettingsDivider()
                CocoSettingsRow(title: "Restart required", subtitle: "Restart Hermes on your Mac to finish.")
            }
        }
        if let summary = record.summary { CocoSettingsNote(summary) }
        CocoSettingsGroup(title: "Provenance") {
            CocoSettingsRow(title: "Source", trailing: record.provenance.source ?? "Not reported")
            CocoSettingsDivider()
            CocoSettingsRow(title: "Repository", trailing: record.provenance.repository ?? "Not reported")
            CocoSettingsDivider()
            CocoSettingsRow(title: "Commit", trailing: record.provenance.shortSHA ?? "Not reported")
            if let tier = record.provenance.tier {
                CocoSettingsDivider()
                CocoSettingsRow(title: "Catalog tier", trailing: tier)
            }
        }
        if !record.declaredAccess.isEmpty {
            textGroup("Declared access", record.declaredAccess)
        }
        if !record.tools.isEmpty {
            textGroup("Tools", record.tools)
        }
        if !record.settings.isEmpty {
            settings(record)
        }
        if record.isReadOnly {
            CocoSettingsNote("The connected Hermes version does not identify this plugin precisely enough to change it from Coco.")
        } else {
            CocoSettingsGroup {
                if let target = record.updateTarget {
                    CocoSettingsRow(icon: "arrow.down.circle", title: "Update", trailing: target,
                                    action: idle ? { consent = CapabilityConsentContext(subject: .update(record)) } : nil)
                    CocoSettingsDivider(leading: 62)
                }
                CocoSettingsRow(icon: "trash", title: "Remove plugin", destructive: true,
                                action: idle ? { confirmRemove = true } : nil)
            }
        }
        if store.inFlight != nil { ProgressView("Waiting for Hermes…").padding(.horizontal, 12) }
    }

    private func textGroup(_ title: String, _ lines: [String]) -> some View {
        CocoSettingsGroup(title: title) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                Text(line).font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if index < lines.count - 1 { CocoSettingsDivider() }
            }
        }
    }

    @ViewBuilder private func settings(_ record: CapabilityRecord) -> some View {
        CocoSettingsGroup(title: "Settings") {
            ForEach(record.settings) { setting in
                settingRow(setting, editable: !record.isReadOnly)
                if setting.id != record.settings.last?.id { CocoSettingsDivider() }
            }
        }
        let editable = record.settings.filter { !$0.isSecret }
        if !record.isReadOnly, !editable.isEmpty {
            let changed = editable.contains { setting in draft[setting.key].map { $0 != setting.value } ?? false }
            CocoSettingsButton(title: "Save settings", busyTitle: "Saving…", busy: !idle, enabled: changed) { save(record) }
        }
        if record.settings.contains(where: \.isSecret) {
            CocoSettingsNote("Secret settings are stored on your Mac and are never shown or changed from Coco.")
        }
    }

    @ViewBuilder private func settingRow(_ setting: CapabilitySetting, editable: Bool) -> some View {
        let binding = Binding(get: { draft[setting.key] ?? setting.value ?? "" },
                              set: { draft[setting.key] = $0 })
        if setting.isSecret {
            CocoSettingsRow(title: setting.label, subtitle: setting.detail, trailing: "Stored on your Mac")
        } else if !editable {
            CocoSettingsRow(title: setting.label, subtitle: setting.detail, trailing: setting.value ?? "Not set")
        } else {
            VStack(alignment: .leading, spacing: 0) {
                switch setting.kind {
                case .toggle:
                    CocoSettingsToggle(title: setting.label, subtitle: setting.detail,
                                       isOn: Binding(get: { binding.wrappedValue == "true" },
                                                     set: { binding.wrappedValue = $0 ? "true" : "false" }))
                case .choice(let options):
                    CocoSettingsPicker(title: setting.label, selection: binding,
                                       options: options.map { (value: $0, label: $0) })
                case .number:
                    CocoSettingsLabeledField(title: setting.label, placeholder: "Not set", text: binding, keyboard: .decimalPad)
                case .text:
                    CocoSettingsLabeledField(title: setting.label, placeholder: "Not set", text: binding)
                }
                if let detail = setting.detail, setting.kind != .toggle {
                    Text(detail).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 20).padding(.bottom, 12)
                }
            }
            .disabled(!idle)
        }
    }

    private func toggle(_ record: CapabilityRecord, _ value: Bool) {
        message = nil
        Task {
            let outcome = await store.setPluginEnabled(record, enabled: value)
            message = CapabilityConsentSheet.describe(outcome)
        }
    }

    private func save(_ record: CapabilityRecord) {
        message = nil
        let values = draft
        Task {
            let outcome = await store.saveSettings(record, values: values)
            if case .confirmed(let receipt) = outcome, receipt.verified { draft = [:] }
            message = CapabilityConsentSheet.describe(outcome)
        }
    }

    private func remove() {
        guard let record else { return }
        message = nil
        Task {
            let outcome = await store.removePlugin(record)
            if case .confirmed(let receipt) = outcome, receipt.verified {
                onNotice(CapabilityConsentSheet.describe(outcome).map { "\(record.name) removed. \($0)" })
                dismiss()
            } else {
                message = CapabilityConsentSheet.describe(outcome)
            }
        }
    }
}
