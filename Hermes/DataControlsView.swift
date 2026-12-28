import SwiftUI
import UniformTypeIdentifiers

// MARK: - Data controls page

/// Each action is its own row with its own confirmation and receipt.
/// Local and host actions sit in separate groups and never share a button.
struct DataControlsPage: View {
    let onBack: () -> Void
    let onShowArchived: () -> Void
    var onOpenIdeas: (() -> Void)? = nil
    @EnvironmentObject private var connection: HermesConnection
    @State private var sheet: DataControlAction?
    @State private var confirmClear = false
    @State private var receipt: String?

    private var scope: CocoSettingsScope? { CocoSettingsScope(connection) }

    private var personalizationAvailability: PersonalizationResetAvailability {
        guard let server = connection.server else { return .unsupported("Connect to Hermes first.") }
        return PersonalizationResetRegistry.availability(
            for: PersonalizationResetScope(server: server.address, profile: connection.currentProfile))
    }

    var body: some View {
        CocoSettingsPage(title: "Data controls", onBack: onBack) {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "person.crop.circle.badge.checkmark", title: "Your privacy is important to us",
                                subtitle: "Coco connects to your configured Hermes host. Review your host and model provider's data policies.")
            }
            CocoSettingsNote("Coco does not provide a model-training opt-in. Your configured providers have their own data policies.")

            CocoSettingsGroup(title: "On this iPhone") {
                row(.clearLocalCache, enabled: connection.server != nil) { confirmClear = true }
            }
            CocoSettingsNote("This changes only this iPhone. Nothing on Hermes is deleted. To remove the connection itself, open Hermes server.")

            CocoSettingsGroup(title: "On your Mac · \(connection.currentProfile)") {
                row(.exportProfile, enabled: scope != nil) { sheet = .exportProfile }
                CocoSettingsDivider(leading: 62)
                row(.importProfile, enabled: scope != nil) { sheet = .importProfile }
                CocoSettingsDivider(leading: 62)
                row(.resetMemory, enabled: scope != nil) { sheet = .resetMemory }
            }
            CocoSettingsNote(scope == nil
                ? "Connect to Hermes to export, import or reset profile data."
                : "These actions run on your Mac for the profile shown. Export a profile before resetting it.")

            // A reset is offered only where the personalization service can do it.
            if personalizationAvailability == .available || onOpenIdeas != nil {
                CocoSettingsGroup(title: "Personalization") {
                    if let onOpenIdeas {
                        CocoSettingsRow(icon: "sparkles", title: "Ideas personalization", action: onOpenIdeas)
                            .accessibilityIdentifier("ideas.personalization")
                    }
                    if personalizationAvailability == .available {
                        if onOpenIdeas != nil { CocoSettingsDivider(leading: 62) }
                        row(.resetPersonalization, enabled: true) { sheet = .resetPersonalization }
                    }
                }
            }

            CocoSettingsGroup {
                CocoSettingsRow(icon: "archivebox", title: "Archived chats", action: onShowArchived)
            }
            if let receipt {
                CocoSettingsNote(receipt)
                    .accessibilityIdentifier("dataControls.receipt")
            }
        }
        .confirmationDialog("Clear cached conversations?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear cached conversations", role: .destructive) { clearCache() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(DataControlAction.clearLocalCache.impact) }
        .sheet(item: $sheet) { action in
            Group {
                switch action {
                case .exportProfile: ProfileExportSheet(onDone: { sheet = nil })
                case .importProfile: ProfileImportSheet(onDone: { sheet = nil; receipt = $0 })
                case .resetMemory: MemoryResetSheet(onDone: { sheet = nil; receipt = $0 })
                case .resetPersonalization: PersonalizationResetSheet(onDone: { sheet = nil; receipt = $0 })
                default: EmptyView()
                }
            }
            .environmentObject(connection)
        }
        .onChange(of: connection.server) { _, _ in sheet = nil }
    }

    private func row(_ action: DataControlAction, enabled: Bool, perform: @escaping () -> Void) -> some View {
        let location = action.target == .thisDevice ? "This iPhone only" : "On your Mac"
        return CocoSettingsRow(icon: action.icon, title: action.title,
                               subtitle: enabled ? location : location + " · Unavailable",
                               destructive: enabled && action == .removeSavedConnection,
                               action: enabled ? perform : nil)
            .accessibilityHint(action.impact)
            .accessibilityIdentifier("dataControls." + action.rawValue)
    }

    private func clearCache() {
        guard let server = connection.server else { return }
        let index: [OutgoingIndexEntry]
        do { index = try ConversationCache.shared.outgoingIndex() }
        catch { receipt = "Coco could not read pending messages, so nothing was cleared."; return }
        if let blocker = LocalCacheClearPolicy.blocker(outboxServers: index.map(\.target.server), server: server.address) {
            receipt = blocker; return
        }
        ConversationCache.shared.removeAll(server: server.address)
        let remaining = try? ConversationCache.shared.hasProfileData(server: server.address, profile: connection.currentProfile)
        receipt = remaining == false
            ? "Cached conversations for this server were removed from this iPhone. Chats you open again are cached again. Nothing on Hermes changed."
            : "Coco could not confirm that every cached conversation was removed. Nothing on Hermes changed."
    }
}

// MARK: - Export

struct ProfileArchiveDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.gzip] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// The archive stays in memory only. Cancelling, dismissing, a scope change
/// or a failed check discards it; nothing is written until the person picks
/// a destination.
private struct ProfileExportSheet: View {
    let onDone: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @State private var attempt: DataControlsAttempt<CocoSettingsScope>?
    @State private var task: Task<Void, Never>?
    @State private var outcome: ProfileExportOutcome?
    @State private var document: ProfileArchiveDocument?
    @State private var exporting = false
    @State private var saved: String?

    private var scope: CocoSettingsScope? { CocoSettingsScope(connection) }

    var body: some View {
        CocoSettingsPage(title: "Export profile", onBack: close) {
            CocoSettingsGroup(title: "Preview") {
                CocoSettingsRow(icon: "person.crop.circle", title: scope?.profile ?? connection.currentProfile, subtitle: "Hermes profile")
                CocoSettingsDivider(leading: 62)
                CocoSettingsRow(icon: "checkmark.circle", title: "Included",
                                subtitle: "The profile's chats, memory, skills, settings and files, as Hermes packages them.")
                CocoSettingsDivider(leading: 62)
                CocoSettingsRow(icon: "xmark.circle", title: "Left out by Hermes",
                                subtitle: "API keys, .env files, sign-ins, OAuth tokens, browser logins, pairing data and backups. Text secrets are masked.")
                CocoSettingsDivider(leading: 62)
                CocoSettingsRow(icon: "folder", title: "Destination",
                                subtitle: "A location you choose in Files, after Coco checks the archive.")
            }
            CocoSettingsNote("Coco downloads up to \(ByteCountFormatter.string(fromByteCount: Int64(ProfileArchiveInspector.maximumArchiveBytes), countStyle: .file)) and checks every path before offering to save. Nothing is shared or uploaded automatically.")
            if let outcome { CocoSettingsNote(outcome.message).accessibilityIdentifier("export.outcome") }
            if case .ready(let summary) = outcome {
                CocoSettingsGroup {
                    CocoSettingsRow(title: "Contents", subtitle: "\(summary.fileCount) files, \(ByteCountFormatter.string(fromByteCount: summary.contentBytes, countStyle: .file)) uncompressed")
                    if !summary.topLevelItems.isEmpty {
                        CocoSettingsDivider()
                        CocoSettingsRow(title: "Top level", subtitle: summary.topLevelItems.prefix(12).joined(separator: ", "))
                    }
                }
            }
            if let saved { CocoSettingsNote(saved) }
            CocoSettingsGroup {
                if task != nil {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Preparing export…").font(.body)
                        Spacer()
                        Button("Cancel") { cancel() }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color(uiColor: .systemBlue))
                            .frame(minHeight: 44)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12).frame(minHeight: 56)
                } else if document != nil {
                    CocoSettingsRow(icon: "square.and.arrow.down", title: "Save to Files", action: { exporting = true })
                } else {
                    CocoSettingsRow(icon: "arrow.down.doc", title: "Prepare export", action: scope == nil ? nil : { start() })
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: .gzip,
                      defaultFilename: ProfileExportOutcome.filename(profile: attempt?.scope.profile ?? "export")) { result in
            switch result {
            case .success: saved = "Saved. Keep the archive somewhere private; it contains your profile's data."
            case .failure(let error):
                saved = (error as? CocoaError)?.code == .userCancelled
                    ? "Not saved. The prepared archive was discarded."
                    : "The archive was not saved."
            }
            document = nil
        }
        .onChange(of: scope) { _, _ in cancel() }
        .onDisappear { cancel(); document = nil }
    }

    private func close() { cancel(); document = nil; onDone() }

    private func cancel() {
        task?.cancel(); task = nil; attempt = nil
    }

    private func start() {
        guard let scope, task == nil else { return }
        let current = DataControlsAttempt(scope: scope)
        attempt = current; outcome = nil; document = nil; saved = nil
        task = Task { @MainActor in
            defer { if attempt?.id == current.id { task = nil } }
            let status: Int
            let data: Data
            do {
                let (body, response) = try await connection.signedRequest(
                    path: "api/profiles/\(scope.profile)/export/download", method: "POST", json: [String: Any](),
                    stored: scope.server)
                status = (response as? HTTPURLResponse)?.statusCode ?? 0
                data = body
            } catch HermesResponseBudget.LimitError.tooLarge {
                if current.accepts(current: CocoSettingsScope(connection), latest: attempt?.id, cancelled: Task.isCancelled) {
                    outcome = .tooLarge
                }
                return
            } catch {
                if current.accepts(current: CocoSettingsScope(connection), latest: attempt?.id, cancelled: Task.isCancelled) {
                    outcome = .failed
                }
                return
            }
            guard current.accepts(current: CocoSettingsScope(connection), latest: attempt?.id, cancelled: Task.isCancelled) else { return }
            let (result, archive) = await Task.detached(priority: .userInitiated) {
                ProfileExportOutcome.evaluate(status: status, data: data)
            }.value
            guard current.accepts(current: CocoSettingsScope(connection), latest: attempt?.id, cancelled: Task.isCancelled) else { return }
            outcome = result
            document = archive.map(ProfileArchiveDocument.init(data:))
        }
    }
}

// MARK: - Import

private struct ProfileImportSheet: View {
    let onDone: (String?) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @State private var archive = ""
    @State private var name = ""
    @State private var names: [String]?
    @State private var busy = false
    @State private var confirm = false
    @State private var problem: String?

    private var scope: CocoSettingsScope? { CocoSettingsScope(connection) }
    private var verified: Bool {
        guard let scope else { return false }
        return scope.server.baseURL.scheme?.lowercased() == "https" && scope.server.installID?.isEmpty == false
    }
    private var request: ProfileImportRequest? {
        guard let names else { return nil }
        return ProfileImportRequest.make(archive: archive, name: name, existing: names)
    }

    var body: some View {
        CocoSettingsPage(title: "Import profile", onBack: { if !busy { onDone(nil) } }) {
            CocoSettingsNote(DataControlAction.importProfile.impact)
            CocoSettingsGroup(title: "Archive on the Mac") {
                CocoSettingsLabeledField(title: "Archive", placeholder: "/path/to/profile.tar.gz", text: $archive)
                    .disabled(busy || !verified)
                CocoSettingsDivider()
                CocoSettingsLabeledField(title: "New name", placeholder: "Optional", text: $name)
                    .disabled(busy || !verified)
            }
            CocoSettingsNote("Hermes imports an archive that is already on the Mac, by its path there. Picking a file from this iPhone is not supported.")
            if !verified { CocoSettingsNote("Importing needs an HTTPS connection to a Hermes Mac that has confirmed its identity.") }
            if names == nil && verified && problem == nil { CocoSettingsStatusView(status: .loading) }
            if names == nil && verified && problem != nil {
                CocoSettingsGroup { CocoSettingsRow(icon: "arrow.clockwise", title: "Try again", action: { Task { await loadNames() } }) }
            }
            if let problem { CocoSettingsNote(problem) }
            CocoSettingsGroup {
                CocoSettingsRow(icon: "square.and.arrow.down", title: "Import",
                                action: verified && !busy && request != nil ? { confirm = true } : nil)
            }
            if busy { ProgressView("Importing…").padding(.horizontal, 12) }
        }
        .interactiveDismissDisabled(busy)
        .task(id: scope) { await loadNames() }
        .confirmationDialog("Import this archive?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Import") { Task { await perform() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes will create \(request?.name ?? "a new profile named after the archive") from the archive. Existing profiles are never overwritten.")
        }
        .onChange(of: scope) { _, _ in names = nil; confirm = false }
    }

    private func readNames(_ scope: CocoSettingsScope) async -> [String]? {
        guard let (data, response) = try? await connection.signedRequest(path: "api/profiles", stored: scope.server),
              scope.isCurrent(connection), (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return CocoProfileInventory.names(from: object)
    }

    private func loadNames() async {
        guard let scope, verified else { return }
        problem = nil
        let result = await readNames(scope)
        guard scope.isCurrent(connection) else { return }
        names = result
        if result == nil { problem = "Coco could not read the current profiles." }
    }

    private func perform() async {
        guard let scope, verified, !busy, let request else { return }
        busy = true; problem = nil
        defer { busy = false }
        var status: Int?
        var data = Data()
        do {
            let (body, response) = try await connection.signedRequest(path: "api/profiles/import", method: "POST",
                json: request.body, stored: scope.server, allowRelogin: false)
            status = (response as? HTTPURLResponse)?.statusCode
            data = body
        } catch { status = nil }
        guard scope.isCurrent(connection) else { return }
        let after = status == 200 ? await readNames(scope) : nil
        guard scope.isCurrent(connection) else { return }
        let outcome = request.outcome(status: status, data: data, inventoryAfter: after)
        if outcome.succeeded { onDone(outcome.message) } else { problem = outcome.message }
    }
}

// MARK: - Memory reset

private struct MemoryResetSheet: View {
    let onDone: (String?) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @State private var target: MemoryResetTarget = .all
    @State private var busy = false
    @State private var attempted = false
    @State private var confirm = false
    @State private var problem: String?

    private var scope: CocoSettingsScope? { CocoSettingsScope(connection) }
    private var verified: Bool {
        guard let scope else { return false }
        return scope.server.baseURL.scheme?.lowercased() == "https" && scope.server.installID?.isEmpty == false
    }

    var body: some View {
        CocoSettingsPage(title: "Reset memory", onBack: { if !busy { onDone(nil) } }) {
            CocoSettingsNote(DataControlAction.resetMemory.impact)
            CocoSettingsGroup(title: "Profile \(scope?.profile ?? connection.currentProfile)") {
                ForEach(MemoryResetTarget.allCases) { option in
                    Button { target = option } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(option.label).foregroundStyle(Color.primary)
                                Text(option.detail).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                            }
                            Spacer()
                            if target == option {
                                Image(systemName: "checkmark").foregroundStyle(Color(uiColor: .systemBlue)).accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 20).padding(.vertical, 12).frame(minHeight: 56).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilitySelected(target == option)
                    .disabled(busy || attempted)
                    if option != MemoryResetTarget.allCases.last { CocoSettingsDivider() }
                }
            }
            if !verified { CocoSettingsNote("Resetting needs an HTTPS connection to a Hermes Mac that has confirmed its identity.") }
            if let problem { CocoSettingsNote(problem) }
            CocoSettingsGroup {
                CocoSettingsRow(title: "Reset permanently", destructive: true,
                                action: verified && !busy && !attempted ? { confirm = true } : nil)
            }
            if busy { ProgressView("Resetting…") }
        }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Reset \(target.label.lowercased())?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Reset permanently", role: .destructive) { Task { await perform() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(target.detail) for \(scope?.profile ?? "this profile") on Hermes. This cannot be undone.")
        }
        .onChange(of: scope) { _, _ in confirm = false }
    }

    private func perform() async {
        guard let scope, verified, !busy, !attempted else { return }
        busy = true; attempted = true; problem = nil
        defer { busy = false }
        let chosen = target
        var status: Int?
        var data = Data()
        do {
            let (body, response) = try await connection.signedRequest(path: "api/memory/reset", method: "POST",
                json: chosen.body, query: scope.query, stored: scope.server, allowRelogin: false)
            status = (response as? HTTPURLResponse)?.statusCode
            data = body
        } catch { status = nil }
        guard scope.isCurrent(connection) else { return }
        let outcome = MemoryResetReceipt.outcome(status: status, data: data, target: chosen, profile: scope.profile)
        if outcome.succeeded { onDone(outcome.message) } else { problem = outcome.message }
    }
}

// MARK: - Personalization reset (delegated)

private struct PersonalizationResetSheet: View {
    let onDone: (String?) -> Void
    @EnvironmentObject private var connection: HermesConnection
    @State private var busy = false
    @State private var confirm = false
    @State private var problem: String?

    private var scope: PersonalizationResetScope? {
        connection.server.map { PersonalizationResetScope(server: $0.address, profile: connection.currentProfile) }
    }

    var body: some View {
        CocoSettingsPage(title: "Reset personalization", onBack: { if !busy { onDone(nil) } }) {
            CocoSettingsNote(DataControlAction.resetPersonalization.impact)
            if let problem { CocoSettingsNote(problem) }
            CocoSettingsGroup {
                CocoSettingsRow(title: "Reset personalization", destructive: true,
                                action: !busy && scope.map { PersonalizationResetRegistry.availability(for: $0) == .available } == true
                                    ? { confirm = true } : nil)
            }
            if busy { ProgressView("Resetting…") }
        }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Reset personalization?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { Task { await perform() } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func perform() async {
        guard let scope, let coordinator = PersonalizationResetRegistry.coordinator, !busy else { return }
        busy = true; defer { busy = false }
        do {
            let receipt = try await coordinator.reset(scope)
            guard connection.server?.address == scope.server, connection.currentProfile == scope.profile else { return }
            var text = receipt.purged.isEmpty ? "Nothing needed to be reset." : "Reset: " + receipt.purged.joined(separator: ", ") + "."
            if !receipt.skipped.isEmpty { text += " Not changed: " + receipt.skipped.joined(separator: ", ") + "." }
            onDone(text)
        } catch {
            problem = "The reset is unconfirmed. Nothing is retried automatically."
        }
    }
}
