import SwiftUI

// MARK: - Hermes approval settings

/// The parts of the Hermes configuration that decide what it may do without
/// asking. Everything else in the configuration is discarded on read.
struct HermesApprovalSettings: Equatable {
    enum Mode: String, CaseIterable, Identifiable {
        case manual, smart, off
        var id: String { rawValue }
        var title: String {
            switch self {
            case .manual: "Manual"
            case .smart: "Auto"
            case .off: "Off"
            }
        }
        var detail: String {
            switch self {
            case .manual: "Ask me before every risky command"
            case .smart: "Hermes runs what it judges safe, and asks me or refuses the rest"
            case .off: "Run risky commands without asking"
            }
        }
    }

    enum List: String, Identifiable {
        case allowed, denied, sites
        var id: String { rawValue }
    }

    var mode: Mode
    var scheduledAllowed: Bool
    var unattendedAllowed: Bool
    var allowed: [String]
    var denied: [String]
    var sitesBlocked: Bool
    var sites: [String]

    func items(_ list: List) -> [String] {
        switch list {
        case .allowed: allowed
        case .denied: denied
        case .sites: sites
        }
    }

    /// Nil when a value has a shape Coco could misread, so a list is never
    /// shown as empty, or saved back shorter, because part of it was unreadable.
    static func parse(_ object: Any) -> Self? {
        guard let config = object as? [String: Any] else { return nil }
        func section(_ value: Any?) -> [String: Any]? {
            if value == nil || value is NSNull { return [:] }
            return value as? [String: Any]
        }
        func strings(_ value: Any?) -> [String]? {
            if value == nil || value is NSNull { return [] }
            guard let list = value as? [Any] else { return nil }
            let text = list.compactMap { $0 as? String }
            return text.count == list.count ? text : nil
        }
        guard let approvals = section(config["approvals"]),
              let security = section(config["security"]),
              let websites = section(security["website_blocklist"]),
              let allowed = strings(config["command_allowlist"]),
              let denied = strings(approvals["deny"]),
              let sites = strings(websites["domains"]) else { return nil }
        return Self(mode: mode(approvals["mode"]),
                    scheduledAllowed: allows(approvals["cron_mode"]),
                    unattendedAllowed: allows(approvals["unattended_mode"]),
                    allowed: allowed, denied: denied,
                    sitesBlocked: websites["enabled"] as? Bool ?? false, sites: sites)
    }

    /// Reads the mode the way Hermes does: an unquoted `off` arrives as false,
    /// and anything Hermes doesn't recognise makes it ask every time.
    private static func mode(_ value: Any?) -> Mode {
        if let text = value as? String {
            return Mode(rawValue: text.trimmingCharacters(in: .whitespaces).lowercased()) ?? .manual
        }
        if let flag = value as? Bool { return flag ? .manual : .off }
        return .manual
    }

    private static func allows(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        return ["approve", "off", "allow", "yes"].contains(text.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// The smallest configuration change that turns `old` into `self`.
    func patch(from old: Self) -> [String: Any] {
        var approvals: [String: Any] = [:]
        if mode != old.mode { approvals["mode"] = mode.rawValue }
        if scheduledAllowed != old.scheduledAllowed { approvals["cron_mode"] = scheduledAllowed ? "approve" : "deny" }
        if unattendedAllowed != old.unattendedAllowed { approvals["unattended_mode"] = unattendedAllowed ? "approve" : "deny" }
        if denied != old.denied { approvals["deny"] = denied }
        var websites: [String: Any] = [:]
        if sitesBlocked != old.sitesBlocked { websites["enabled"] = sitesBlocked }
        if sites != old.sites { websites["domains"] = sites }
        var patch: [String: Any] = [:]
        if !approvals.isEmpty { patch["approvals"] = approvals }
        if !websites.isEmpty { patch["security"] = ["website_blocklist": websites] }
        if allowed != old.allowed { patch["command_allowlist"] = allowed }
        return patch
    }

    /// A host name, from whatever was typed or pasted. Blocking a site also
    /// blocks its subdomains.
    static func site(_ text: String) -> String? {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = value.range(of: "://") { value = String(value[scheme.upperBound...]) }
        value = String(value.prefix { !"/?#:".contains($0) })
        if value.hasPrefix("www.") { value.removeFirst(4) }
        guard value.count <= 253, value.range(of: #"^(\*\.)?([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9-]{2,}$"#,
                                              options: .regularExpression) != nil else { return nil }
        return value
    }

    /// A blocked command. One that is nothing but wildcards would stop everything.
    static func command(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 512, !value.contains(where: \.isNewline),
              value.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return value
    }
}

@MainActor
final class HermesApprovalStore: ObservableObject {
    @Published private(set) var settings: HermesApprovalSettings?
    @Published private(set) var scope: CocoSettingsScope?
    @Published private(set) var status: CocoSettingsReadStatus = .disconnected
    @Published private(set) var saving = false
    @Published var notice: String?

    func load(_ connection: HermesConnection) async {
        guard !saving else { return }
        guard let captured = CocoSettingsScope(connection) else {
            settings = nil; scope = nil; status = .disconnected; return
        }
        if scope != captured { settings = nil; notice = nil }
        if settings == nil { status = .loading }
        do {
            let value = try await read(connection, captured)
            guard captured.isCurrent(connection), !saving else { return }
            settings = value; scope = captured; status = value == nil ? .failed : .ready
        } catch {
            if captured.isCurrent(connection) { settings = nil; status = .failed }
        }
    }

    /// Sends only the changed values, and shows the result Hermes reads back.
    @discardableResult
    func save(_ connection: HermesConnection, _ change: (inout HermesApprovalSettings) -> Void) async -> Bool {
        guard !saving, let scope, scope.isCurrent(connection), let shown = settings,
              scope.server.baseURL.scheme?.lowercased() == "https" else { return false }
        var wanted = shown
        change(&wanted)
        guard wanted != shown else { return true }
        saving = true; notice = nil
        defer { saving = false }
        do {
            // Lists are saved whole, so never write over a newer one.
            guard let live = try await read(connection, scope), scope.isCurrent(connection) else {
                notice = "Coco couldn't read the current settings, so nothing was changed."; return false
            }
            guard live == shown else {
                settings = live
                notice = "These settings changed on Hermes. They're up to date now, so try again."; return false
            }
            let (data, response) = try await connection.signedRequest(
                path: "api/config", method: "PUT",
                json: ["config": wanted.patch(from: shown), "profile": scope.profile],
                query: scope.query, stored: scope.server, allowRelogin: false)
            guard scope.isCurrent(connection) else { return false }
            let accepted = (response as? HTTPURLResponse)?.statusCode == 200
                && (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["ok"] as? Bool == true
            guard let after = try await read(connection, scope), scope.isCurrent(connection) else {
                settings = nil; status = .failed; return false
            }
            settings = after
            if accepted, after == wanted { return true }
            notice = "Hermes didn't keep this change. The settings shown are what it uses now."
            return false
        } catch {
            guard scope.isCurrent(connection) else { return false }
            // The change may or may not have landed: show nothing until it is read again.
            settings = nil; status = .failed
            notice = "The connection dropped while saving. Check the settings before trying again."
            return false
        }
    }

    private func read(_ connection: HermesConnection, _ scope: CocoSettingsScope) async throws -> HermesApprovalSettings? {
        let (data, response) = try await connection.signedRequest(path: "api/config", query: scope.query, stored: scope.server)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return HermesApprovalSettings.parse(try JSONSerialization.jsonObject(with: data))
    }
}

/// One list of rules: read it, remove an entry, and add one where that makes sense.
struct HermesApprovalListPage: View {
    let list: HermesApprovalSettings.List
    @ObservedObject var store: HermesApprovalStore
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var removing: String?

    private var editable: Bool {
        !store.saving && store.scope == CocoSettingsScope(connection)
            && store.scope?.server.baseURL.scheme?.lowercased() == "https"
    }
    private var title: String {
        switch list {
        case .allowed: "Always allowed"
        case .denied: "Blocked commands"
        case .sites: "Blocked websites"
        }
    }
    private var explanation: String {
        switch list {
        case .allowed: "Risky commands you told Hermes to always allow. Remove one and Hermes asks about it again, unless approvals are off."
        case .denied: "Hermes never runs a command that matches one of these, even when approvals are off. A * stands for anything."
        case .sites: "Hermes won't open these sites or their subdomains with its web and browser tools. A change can take half a minute to apply."
        }
    }
    private var entry: String? {
        list == .sites ? HermesApprovalSettings.site(draft) : HermesApprovalSettings.command(draft)
    }

    var body: some View {
        CocoSettingsPage(title: title, onBack: { dismiss() }) {
            CocoSettingsNote(explanation)
            if let settings = store.settings, store.scope == CocoSettingsScope(connection) {
                if list == .sites {
                    CocoSettingsGroup {
                        CocoSettingsToggle(title: "Block these websites", isOn: Binding(
                            get: { settings.sitesBlocked },
                            set: { value in Task { await store.save(connection) { $0.sitesBlocked = value } } }))
                            .disabled(!editable)
                    }
                }
                let items = settings.items(list)
                CocoSettingsGroup {
                    if items.isEmpty {
                        CocoSettingsRow(title: list == .allowed ? "Nothing is always allowed" : "Nothing blocked yet")
                    }
                    ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                        HStack(spacing: 12) {
                            Text(verbatim: item).font(.body).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button { removing = item } label: {
                                Image(systemName: "minus.circle").font(.system(size: 21, weight: .regular))
                                    .foregroundStyle(CocoSettingsStyle.secondary)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).disabled(!editable)
                            .accessibilityLabel("Remove \(item)")
                        }
                        .padding(.leading, 20).padding(.trailing, 8).padding(.vertical, 6)
                        if index != items.count - 1 { CocoSettingsDivider(leading: 20) }
                    }
                }
                if list != .allowed {
                    CocoSettingsGroup(title: list == .sites ? "Block a website" : "Block a command") {
                        CocoSettingsField(placeholder: list == .sites ? "example.com" : "git push --force*", text: $draft)
                            .disabled(!editable)
                    }
                    CocoSettingsButton(title: "Block", busyTitle: "Saving…", busy: store.saving,
                                       enabled: editable && entry.map { !items.contains($0) } == true) { add() }
                }
            } else {
                CocoSettingsStatusView(status: store.status == .ready ? .loading : store.status,
                                       retry: { Task { await store.load(connection) } })
            }
            if let notice = store.notice { CocoSettingsNote(notice) }
        }
        .interactiveDismissDisabled(store.saving)
        .alert(list == .allowed ? "Stop always allowing this?" : "Stop blocking this?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { item in
            Button("Remove", role: .destructive) { remove(item) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(verbatim: $0) }
    }

    private func add() {
        guard let entry else { return }
        Task {
            let saved = await store.save(connection) {
                if list == .sites { $0.sites.append(entry); $0.sitesBlocked = true } else { $0.denied.append(entry) }
            }
            if saved { draft = "" }
        }
    }

    private func remove(_ item: String) {
        Task {
            await store.save(connection) {
                switch list {
                case .allowed: $0.allowed.removeAll { $0 == item }
                case .denied: $0.denied.removeAll { $0 == item }
                case .sites: $0.sites.removeAll { $0 == item }
                }
            }
        }
    }
}
