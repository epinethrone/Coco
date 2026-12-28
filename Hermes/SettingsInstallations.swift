import SwiftUI

// MARK: - Installations and fleet

/// Saved Hermes installations on this iPhone, the attached host's fleet, and
/// connection diagnostics. Unlinking is always local; deleting anything on a
/// host is not offered here.
struct SettingsInstallationsView: View {
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection

    var body: some View {
        InstallationsPage(store: connection.installations, onBack: onBack)
    }
}

private struct InstallationsPage: View {
    @ObservedObject var store: InstallationStore
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @State private var adding = false
    @State private var detail: InstallationRecord.ID?
    @State private var failure: String?

    var body: some View {
        CocoSettingsPage(title: "Installations", onBack: onBack, onAdd: { adding = true }) {
            CocoSettingsGroup(title: "On this iPhone") {
                if store.installations.isEmpty {
                    CocoSettingsRow(icon: "server.rack", title: "No installations saved",
                                    subtitle: "Add a Hermes dashboard address to connect.")
                }
                ForEach(Array(store.installations.enumerated()), id: \.element.id) { index, record in
                    if index > 0 { CocoSettingsDivider(leading: 60) }
                    InstallationRow(record: record, active: connection.activeInstallation?.id == record.id,
                                    state: connection.activeInstallation?.id == record.id ? connection.state : nil) {
                        detail = record.id
                    }
                }
            }
            CocoSettingsNote("Unlinking removes a saved connection and its password from this iPhone only. Profiles and agents on the host are never deleted from here.")
            if let failure { CocoSettingsNote(failure) }
            if connection.state == .connected {
                FleetSection()
            }
        }
        .sheet(isPresented: $adding) {
            AddInstallationSheet(onDone: { adding = false })
        }
        .sheet(item: Binding(get: { detail.map(DetailID.init) }, set: { detail = $0?.id })) { item in
            InstallationDetailPage(store: store, id: item.id, onBack: { detail = nil })
        }
    }

    private struct DetailID: Identifiable { let id: UUID }
}

private struct InstallationRow: View {
    let record: InstallationRecord
    let active: Bool
    let state: HermesConnection.State?
    let action: () -> Void

    private var status: String {
        if record.manuallyDisconnected { return "Disconnected" }
        if record.compatibility == .identityMismatch { return "Identity changed" }
        if record.compatibility == .unsupportedVersion { return "Update Hermes" }
        if record.auth == .refused { return "Sign-in refused" }
        if let state {
            switch state {
            case .connected: return "Connected"
            case .connecting: return "Connecting"
            case .failed: return "Could not connect"
            case .disconnected, .notConfigured: return "Not connected"
            }
        }
        return record.reachability == .unreachable ? "Unreachable" : "Saved"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: record.kind.icon)
                    .font(.system(size: 23))
                    .frame(width: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.label).font(.body).foregroundStyle(Color.primary)
                    Text([record.hostLabel, record.profileName, status].joined(separator: " · "))
                        .font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if active {
                    Image(systemName: "checkmark").font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 16))
                    .foregroundStyle(CocoSettingsStyle.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(record.label), \(record.kind.label), profile \(record.profileName), \(status)")
        .accessibilityHint("Shows diagnostics and actions")
        .accessibilitySelected(active)
    }
}

// MARK: - Detail and diagnostics

private struct InstallationDetailPage: View {
    @ObservedObject var store: InstallationStore
    let id: UUID
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat
    @State private var confirmUnlink = false
    @State private var confirmSwitch = false
    @State private var failure: String?

    var body: some View {
        if let record = store.record(id) {
            content(record)
        } else {
            CocoSettingsPage(title: "Installation", onBack: onBack) {
                CocoSettingsNote("This installation is no longer saved on this iPhone.")
            }
        }
    }

    private func content(_ record: InstallationRecord) -> some View {
        let diagnostics = connection.diagnostics(for: record)
        let active = connection.activeInstallation?.id == record.id
        let pending = connection.pendingCount(for: record) + (active ? chat.parkedApprovalCount : 0)
        return CocoSettingsPage(title: record.label, onBack: onBack) {
            CocoSettingsGroup(title: "Connection") {
                CocoSettingsRow(icon: record.kind.icon, title: "Kind", trailing: record.kind.label)
                CocoSettingsDivider(leading: 60)
                CocoSettingsRow(icon: "link", title: "Host", trailing: diagnostics.hostLabel)
                CocoSettingsDivider(leading: 60)
                CocoSettingsRow(icon: diagnostics.transport == .https ? "lock" : "exclamationmark.shield",
                                title: "Transport", trailing: transportLabel(diagnostics.transport))
                CocoSettingsDivider(leading: 60)
                CocoSettingsRow(icon: "person.crop.circle", title: "Profile", trailing: record.profileName)
            }
            CocoSettingsGroup(title: "Diagnostics") {
                CocoSettingsRow(icon: "dot.radiowaves.left.and.right", title: "Reachability",
                                trailing: reachabilityLabel(diagnostics.reachability))
                CocoSettingsDivider(leading: 60)
                CocoSettingsRow(icon: "key", title: "Sign-in", trailing: authLabel(diagnostics.auth))
                CocoSettingsDivider(leading: 60)
                CocoSettingsRow(icon: "checkmark.seal", title: "Compatibility",
                                subtitle: diagnostics.hostVersion.map { "Hermes \($0)" },
                                trailing: compatibilityLabel(diagnostics.compatibility))
                CocoSettingsDivider(leading: 60)
                CocoSettingsRow(icon: "number", title: "Installation identity", trailing: diagnostics.installationIdentity)
                if let checked = diagnostics.lastCheckedAt {
                    CocoSettingsDivider(leading: 60)
                    CocoSettingsRow(icon: "clock", title: "Last checked",
                                    trailing: checked.formatted(.relative(presentation: .named)))
                }
            }
            if let problem = diagnostics.lastFailure {
                CocoSettingsNote("Last problem: \(problem)")
            }
            if pending > 0 {
                CocoSettingsNote("\(pending) pending item\(pending == 1 ? "" : "s") belong\(pending == 1 ? "s" : "") to this installation. They stay with it and are never sent to another host or profile.")
            }
            CocoSettingsGroup {
                if !active {
                    CocoSettingsRow(icon: "arrow.left.arrow.right", title: "Use this installation",
                                    action: { confirmSwitch = true })
                    CocoSettingsDivider(leading: 60)
                }
                if record.manuallyDisconnected || !active || connection.state != .connected {
                    CocoSettingsRow(icon: "arrow.clockwise", title: "Reconnect", action: {
                        failure = nil
                        _ = chat.saveVisibleConversation()
                        Task { await connection.reconnectInstallation(record.id) }
                    })
                } else {
                    CocoSettingsRow(icon: "pause.circle", title: "Disconnect",
                                    action: { connection.disconnectInstallation(record.id) })
                }
            }
            if let failure { CocoSettingsNote(failure) }
            CocoSettingsGroup {
                CocoSettingsRow(icon: "link.badge.minus", title: "Unlink from this iPhone", destructive: true,
                                action: { confirmUnlink = true })
                    .accessibilityHint("Removes the saved connection from this iPhone. Nothing is deleted on the host.")
            }
            CocoSettingsNote("Unlinking does not delete this installation's profiles or agents. To delete a profile on the host, use Profiles while connected to it.")
        }
        .confirmationDialog("Use \(record.label)?", isPresented: $confirmSwitch, titleVisibility: .visible) {
            Button("Switch installation") {
                failure = nil
                _ = chat.saveVisibleConversation()
                do {
                    try connection.selectInstallation(record.id)
                    Task { await connection.connect() }
                } catch {
                    failure = (error as? HermesFailure)?.message ?? "Could not switch installations."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Conversations and pending messages stay with the installation that owns them. Activity on this iPhone restarts for the new installation.")
        }
        .confirmationDialog("Unlink \(record.label) from this iPhone?", isPresented: $confirmUnlink,
                            titleVisibility: .visible) {
            if pending == 0 {
                Button("Unlink", role: .destructive) { unlink(record, removeLocalData: active) }
            } else {
                Button("Unlink and remove local data", role: .destructive) { unlink(record, removeLocalData: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(pending == 0
                 ? "This removes the saved address and password from this iPhone. Profiles and agents on the host are not deleted."
                 : "Pending messages or approvals still belong to this installation. Unlinking removes them from this iPhone. Profiles and agents on the host are not deleted.")
        }
    }

    private func unlink(_ record: InstallationRecord, removeLocalData: Bool) {
        do {
            try connection.unlinkInstallation(record.id, removeLocalData: removeLocalData)
            onBack()
        } catch {
            failure = (error as? HermesFailure)?.message ?? "Could not unlink this installation."
        }
    }

    private func transportLabel(_ value: ConnectionDiagnostics.Transport) -> String {
        switch value {
        case .https: "HTTPS"
        case .privateHTTP: "HTTP · local network"
        case .unsafe: "Unsafe"
        }
    }

    private func reachabilityLabel(_ value: InstallationReachability) -> String {
        switch value {
        case .unknown: "Not checked"
        case .reachable: "Reachable"
        case .unreachable: "Unreachable"
        }
    }

    private func authLabel(_ value: InstallationAuthState) -> String {
        switch value {
        case .unknown: "Not checked"
        case .signedIn: "Signed in"
        case .refused: "Refused"
        case .unsupported: "Not supported"
        }
    }

    private func compatibilityLabel(_ value: InstallationCompatibility) -> String {
        switch value {
        case .unknown: "Not checked"
        case .supported: "Supported"
        case .unsupportedVersion: "Update needed"
        case .identityMismatch: "Identity changed"
        case .missingIdentity: "Identity not proved"
        }
    }
}

// MARK: - Fleet on the attached host

@MainActor
private final class FleetModel: ObservableObject {
    enum Phase: Equatable { case idle, loading, ready, unsupported, failed(String) }
    @Published var phase: Phase = .idle
    @Published var registry: GatewayConnectionsRegistry?
    @Published var snapshot: CloudMachinesSnapshot?
    @Published var cloudFailure: String?
    @Published var actionFailure: String?

    func load(_ client: FleetClient, refresh: Bool = false) async {
        phase = .loading
        actionFailure = nil
        do {
            registry = try await client.listConnections()
            phase = .ready
        } catch FleetError.unsupportedOnThisSurface {
            registry = nil
            phase = .unsupported
        } catch FleetError.stale {
            return
        } catch {
            phase = .failed((error as? FleetError)?.message ?? "Could not load saved gateways.")
        }
        do {
            snapshot = try await (refresh ? client.refreshCloudMachines() : client.cloudMachines())
            cloudFailure = nil
        } catch FleetError.stale {
            return
        } catch {
            // Keep the last good rows, flagged as not verified.
            cloudFailure = (error as? FleetError)?.message ?? "Could not load cloud machines."
        }
    }
}

private struct FleetSection: View {
    @EnvironmentObject private var connection: HermesConnection
    @StateObject private var model = FleetModel()
    @State private var unlinkTarget: GatewayConnectionRow?

    private var client: FleetClient { FleetClient(transport: connection, fence: connection.identityFence) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            CocoSettingsGroup(title: "Saved gateways on \(connection.server?.hostLabel ?? "this host")") {
                switch model.phase {
                case .idle, .loading:
                    CocoSettingsRow(icon: "hourglass", title: "Loading…")
                case .unsupported:
                    CocoSettingsRow(icon: "info.circle", title: "Not available on this connection",
                                    subtitle: "This host manages saved gateways from its own dashboard.")
                case .failed(let message):
                    CocoSettingsRow(icon: "exclamationmark.triangle", title: "Could not load", subtitle: message,
                                    action: { Task { await model.load(client) } })
                case .ready:
                    gatewayRows
                }
            }
            if let snapshot = model.snapshot, !snapshot.accounts.isEmpty || model.cloudFailure != nil {
                cloudGroup(snapshot)
            } else if let failure = model.cloudFailure, model.phase != .unsupported {
                CocoSettingsNote(failure)
            }
            if let failure = model.actionFailure { CocoSettingsNote(failure) }
            CocoSettingsGroup {
                CocoSettingsRow(icon: "arrow.clockwise", title: model.phase == .loading ? "Checking…" : "Refresh",
                                action: model.phase == .loading ? nil : { Task { await model.load(client, refresh: true) } })
                    .accessibilityHint("Asks the host to list its gateways and cloud machines again")
            }
        }
        .task(id: connection.server) { await model.load(client) }
        .confirmationDialog("Unlink \(unlinkTarget?.label ?? "gateway")?",
                            isPresented: Binding(get: { unlinkTarget != nil }, set: { if !$0 { unlinkTarget = nil } }),
                            titleVisibility: .visible) {
            if let row = unlinkTarget {
                Button("Unlink saved gateway", role: .destructive) { unlink(row) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(unlinkTarget?.isCloudLinked == true
                 ? "Removes this saved link from the host's list and stops it being added again. The cloud machine and its profiles are not deleted."
                 : "Removes this saved link from the host's list. The remote agent and its profiles are not deleted.")
        }
    }

    @ViewBuilder private var gatewayRows: some View {
        let rows = model.registry?.connections ?? []
        let unvouched = Set((model.registry.flatMap { registry in
            model.snapshot.map { FleetHealth.unvouchedRows(registry, snapshot: $0) }
        } ?? []).map(\.id))
        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
            if index > 0 { CocoSettingsDivider(leading: 60) }
            HStack(spacing: 14) {
                Image(systemName: icon(row.kind)).font(.system(size: 23)).frame(width: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.label).font(.body)
                    Text(subtitle(row, unvouched: unvouched.contains(row.id)))
                        .font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if row.isUnlinkable {
                    Button("Unlink") { unlinkTarget = row }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                        .buttonStyle(.plain)
                        .frame(minHeight: 44)
                        .accessibilityHint("Removes this saved link. Nothing is deleted on the remote agent.")
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .frame(minHeight: 56)
            .accessibilityElement(children: .contain)
        }
        if let quarantined = model.registry?.quarantined, !quarantined.isEmpty {
            CocoSettingsDivider(leading: 60)
            CocoSettingsRow(icon: "exclamationmark.triangle", title: "\(quarantined.count) unreadable entr\(quarantined.count == 1 ? "y" : "ies")",
                            subtitle: "Kept on the host unchanged.")
        }
    }

    private func cloudGroup(_ snapshot: CloudMachinesSnapshot) -> some View {
        let now = Date()
        let rows = snapshot.accounts.flatMap { listing in listing.machines.map { (listing, $0) } }
        return CocoSettingsGroup(title: "Cloud machines") {
            if rows.isEmpty {
                CocoSettingsRow(icon: "cloud", title: "No cloud machines listed",
                                subtitle: model.cloudFailure)
            }
            ForEach(Array(rows.enumerated()), id: \.element.1.id) { index, pair in
                let (listing, machine) = pair
                let health = FleetHealth.classify(machine, in: listing, now: now)
                if index > 0 { CocoSettingsDivider(leading: 60) }
                HStack(spacing: 14) {
                    Image(systemName: health.isStale ? "exclamationmark.icloud" : "cloud")
                        .font(.system(size: 23)).frame(width: 26).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(machine.name ?? machine.id).font(.body)
                        Text(cloudSubtitle(health)).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if health == .disconnected, listing.account?.canConnect != false {
                        Button("Reconnect") { reconnect(machine) }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBlue))
                            .buttonStyle(.plain)
                            .frame(minHeight: 44)
                            .accessibilityHint("Adds this machine back to the host's saved gateways")
                    } else if health == .missing, let id = machine.connectionId,
                              let row = model.registry?.connections.first(where: { $0.id == id }), row.isUnlinkable {
                        Button("Unlink") { unlinkTarget = row }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.red)
                            .buttonStyle(.plain)
                        .frame(minHeight: 44)
                            .accessibilityHint("Removes the stale saved link. Nothing is deleted on the cloud machine.")
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .frame(minHeight: 56)
                .accessibilityElement(children: .contain)
            }
        }
    }

    private func cloudSubtitle(_ health: FleetEntryHealth) -> String {
        if case .unverified(let reason) = health { return "Not verified · " + reason }
        return health.label
    }

    private func icon(_ kind: GatewayConnectionKind) -> String {
        switch kind {
        case .local: "desktopcomputer"
        case .remote: "network"
        case .cloud: "cloud"
        case .ssh: "terminal"
        case .unknown: "questionmark.circle"
        }
    }

    private func subtitle(_ row: GatewayConnectionRow, unvouched: Bool) -> String {
        var parts: [String] = []
        switch row.kind {
        case .local: parts.append("This gateway")
        case .remote: parts.append("Remote")
        case .cloud: parts.append("Cloud")
        case .ssh: parts.append("SSH")
        case .unknown: parts.append("Unknown kind")
        }
        if row.isAdoptedHandSaved { parts.append("Linked to a cloud machine") }
        if model.registry?.primary == row.id { parts.append("Primary") }
        if unvouched { parts.append("Not verified by a complete listing") }
        return parts.joined(separator: " · ")
    }

    private func unlink(_ row: GatewayConnectionRow) {
        unlinkTarget = nil
        let client = client
        Task {
            do { model.registry = try await client.unlinkConnection(row) }
            catch { model.actionFailure = (error as? FleetError)?.message ?? "Could not unlink." }
        }
    }

    private func reconnect(_ machine: CloudMachine) {
        let client = client
        Task {
            do {
                try await client.reconnectCloudAgent(machine.id)
                await model.load(client, refresh: true)
            } catch { model.actionFailure = (error as? FleetError)?.message ?? "Could not reconnect." }
        }
    }
}

// MARK: - Adding

private struct AddInstallationSheet: View {
    let onDone: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @State private var label = ""
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var kind: InstallationKind = .local
    @State private var kindChosen = false
    @State private var failure: String?

    var body: some View {
        CocoSettingsPage(title: "Add installation", onBack: onDone) {
            CocoSettingsGroup {
                CocoSettingsLabeledField(title: "Name", placeholder: "Optional", text: $label)
                CocoSettingsDivider()
                CocoSettingsLabeledField(title: "Address", placeholder: "your-mac.ts.net", text: $address, keyboard: .URL)
                CocoSettingsDivider()
                CocoSettingsLabeledField(title: "Username", placeholder: "Dashboard username", text: $username)
                CocoSettingsDivider()
                CocoSettingsLabeledField(title: "Password", placeholder: "Dashboard password", text: $password, secure: true)
            }
            CocoSettingsGroup(title: "Installation kind") {
                ForEach(Array(InstallationKind.allCases.enumerated()), id: \.element) { index, item in
                    if index > 0 { CocoSettingsDivider() }
                    Button {
                        kind = item
                        kindChosen = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: item.icon)
                                .frame(width: 26)
                                .accessibilityHidden(true)
                            Text(item.label)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            if kindChosen && kind == item {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color(uiColor: .systemBlue))
                                    .accessibilityHidden(true)
                            }
                        }
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .frame(minHeight: 52)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(kindChosen && kind == item ? .isSelected : [])
                }
            }
            if !kindChosen {
                CocoSettingsNote("If you leave the kind unselected, Coco determines it from the address.")
            }
            if address.lowercased().hasPrefix("http://") {
                CocoSettingsNote("This address is not encrypted. Use it only on a trusted home network or through an encrypted tunnel; HTTPS is safer.")
            }
            if let failure { CocoSettingsNote(failure) }
            CocoSettingsButton(title: "Save", enabled: !address.trimmingCharacters(in: .whitespaces).isEmpty, action: save)
            CocoSettingsNote("Saving stores the password in this iPhone's Keychain only. Switch to the installation to verify it.")
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func save() {
        failure = nil
        do {
            try connection.addInstallation(address: address, username: username, password: password,
                                           kind: kindChosen ? kind : nil, label: label)
            onDone()
        } catch {
            failure = (error as? HermesFailure)?.message ?? "Could not save this installation."
        }
    }
}
