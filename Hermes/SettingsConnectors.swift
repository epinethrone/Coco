import SwiftUI
import UIKit
import EventKit
import Contacts
import HealthKit
import UniformTypeIdentifiers

// MARK: - Connectors

/// The connectors page's data, held outside the sheet
/// (owned by the root view) so reopening the page shows
/// the last list at once instead of loading again.
@MainActor
final class ConnectorsStore: ObservableObject {
    @Published private(set) var platforms: [ConnectorsView.ConnectorRow] = []
    @Published private(set) var available: [ConnectorsView.ConnectorRow] = []
    @Published private(set) var servers: [ConnectorsView.ConnectorRow] = []
    @Published private(set) var messagingLoaded = false
    @Published private(set) var mcpLoaded = false
    var loaded: Bool { mcpLoaded }
    private var scope: Scope?
    private var ticket = UUID()
    private var loading = false
    @Published private(set) var changing = Set<String>()

    private struct Scope: Equatable {
        let server: StoredHermesServer
        let profile: String
        let generation: UUID
    }
    private func currentScope(_ connection: HermesConnection) -> Scope? {
        guard connection.state == .connected, let server = connection.server else { return nil }
        return Scope(server: server, profile: connection.currentProfile,
                     generation: connection.authenticationGeneration)
    }
    func reset() {
        ticket = UUID()
        scope = nil; loading = false; changing = []
        platforms = []; available = []; servers = []
        messagingLoaded = false; mcpLoaded = false
    }

    func load(connection: HermesConnection) async {
        let current = currentScope(connection)
        if scope != current { reset() }
        guard let current, !loading else { return }
        if messagingLoaded && mcpLoaded { return }
        scope = current
        let request = UUID(); ticket = request; loading = true
        defer { if ticket == request { loading = false } }
        let query = [URLQueryItem(name: "profile", value: current.profile)]
        if !messagingLoaded {
            if let (data, response) = try? await connection.signedRequest(path: "api/messaging/platforms", query: query),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let configured = object["platforms"] as? [[String: Any]],
               let candidates = object["available"] as? [[String: Any]],
               !Task.isCancelled, ticket == request, currentScope(connection) == current {
                platforms = configured.compactMap(ConnectorsView.platformRow(from:))
                available = candidates.compactMap(ConnectorsView.platformRow(from:))
                messagingLoaded = true
            }
        }
        guard !Task.isCancelled, ticket == request, currentScope(connection) == current else { return }
        if !mcpLoaded {
            if let (data, response) = try? await connection.signedRequest(path: "api/mcp/servers", query: query),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let object = try? JSONSerialization.jsonObject(with: data),
               let records = (object as? [[String: Any]]) ?? ((object as? [String: Any])?["servers"] as? [[String: Any]]),
               !Task.isCancelled, ticket == request, currentScope(connection) == current {
                servers = records.compactMap { row in
                    guard let name = (row["name"] as? String) ?? (row["id"] as? String),
                          let enabled = (row["enabled"] as? Bool) ?? (row["disabled"] as? Bool).map({ !$0 }) else { return nil }
                    let host = (row["url"] as? String).flatMap { URL(string: $0)?.host }
                    let detail = (row["description"] as? String) ?? host ?? "Runs on your computer"
                    return ConnectorsView.ConnectorRow(
                        id: name, name: name, detail: detail, connected: enabled, isServer: true,
                        signsIn: host != nil && row["auth"] as? String != "header",
                        removable: row["source"] as? String != "plugin")
                }
                mcpLoaded = true
            }
        }
    }

    /// Explicit scoped mutation, followed by an independent inventory read.
    /// No optimistic toggle or automatic resend after an ambiguous response.
    func setServerEnabled(_ row: ConnectorsView.ConnectorRow, enabled: Bool,
                          connection: HermesConnection) async -> Bool {
        guard let current = currentScope(connection), scope == current,
              mcpLoaded, servers.contains(where: { $0.id == row.id }),
              row.id.range(of: "^[A-Za-z0-9][A-Za-z0-9_-]*$", options: .regularExpression) != nil,
              changing.isEmpty else { return false }
        changing.insert(row.id)
        defer { changing.remove(row.id) }
        let query = [URLQueryItem(name: "profile", value: current.profile)]
        let result = try? await connection.signedRequest(
            path: "api/mcp/servers/\(row.id)/enabled", method: "PUT",
            json: ["enabled": enabled], query: query, allowRelogin: false)
        guard !Task.isCancelled, currentScope(connection) == current else { return false }
        mcpLoaded = false; servers = []
        await load(connection: connection)
        return (result?.1 as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true
            && currentScope(connection) == current && mcpLoaded
            && servers.first(where: { $0.id == row.id })?.connected == enabled
    }

    // MARK: Hosted accounts

    struct Service: Identifiable, Equatable {
        let id: String
        let name: String
        let detail: String
        let category: String
    }
    enum HostedState: Equatable { case idle, loading, ready, failed(String) }
    enum LinkPhase: Equatable { case preparing, signingIn, checking, failed(String) }

    @Published private(set) var services: [Service] = []
    @Published private(set) var accounts: [ConnectorAccount] = []
    @Published private(set) var hostedState: HostedState = .idle
    /// The one sign-in under way, or the last one that failed.
    @Published private(set) var link: (service: String, phase: LinkPhase)?
    @Published private(set) var removing: String?
    private var hostedScope: HermesChat.ConnectorScope?
    private var hostedTicket = UUID()
    private var linkTicket = UUID()
    private let browser = ConnectorBrowser()

    var linking: Bool {
        guard let link else { return false }
        if case .failed = link.phase { return false }
        return true
    }
    func accounts(for service: String) -> [ConnectorAccount] {
        accounts.filter { $0.connector == service && $0.isShown }
    }
    func isConnected(_ service: String) -> Bool { accounts(for: service).contains { $0.status == .active } }
    /// Closing the page ends a sign-in that has not finished. The host never
    /// counts one of those as an account, so nothing is left behind to undo.
    func abandonLink() {
        linkTicket = UUID()
        link = nil
        browser.close()
    }

    func resetHosted() {
        hostedTicket = UUID(); linkTicket = UUID()
        services = []; accounts = []; hostedState = .idle; hostedScope = nil
        link = nil; removing = nil
        browser.close()
    }

    /// Reads the services this host can connect and the accounts it holds. A
    /// failed refresh keeps the last list for the same server and profile.
    func loadHosted(chat: HermesChat) async {
        guard let scope = chat.connectorScope else {
            if services.isEmpty { hostedState = .failed("Connect to your Hermes computer to see your connectors.") }
            return
        }
        if hostedScope != scope { resetHosted(); hostedScope = scope }
        let ticket = UUID(); hostedTicket = ticket
        if services.isEmpty { hostedState = .loading }
        do {
            let catalog = try await chat.connectorRPC(.catalog, scope: scope)
            let status = try await chat.connectorRPC(.list, scope: scope)
            guard status["available"] as? Bool == true else {
                guard ticket == hostedTicket else { return }
                services = []; accounts = []
                hostedState = .failed("Connectors are turned off on your Hermes computer."); return
            }
            let held = try await chat.connectorRPC(.accounts, scope: scope)
            guard ticket == hostedTicket, hostedScope == scope else { return }
            let off = Set((status["connectors"] as? [[String: Any]] ?? [])
                .filter { $0["enabled"] as? Bool == false }.compactMap { $0["connector"] as? String })
            services = Self.services(from: catalog).filter { !off.contains($0.id) }
            accounts = (held["accounts"] as? [[String: Any]] ?? []).compactMap(ConnectorAccount.init)
            hostedState = .ready
        } catch {
            guard ticket == hostedTicket, !(error is CancellationError) else { return }
            if services.isEmpty { hostedState = .failed(ConnectorProblem.text(error)) }
        }
    }

    static func services(from catalog: [String: Any]) -> [Service] {
        var seen = Set<String>()
        return (catalog["connectors"] as? [[String: Any]] ?? []).compactMap { row in
            guard let slug = row["slug"] as? String, ConnectorRequest.isSlug(slug),
                  let name = row["name"] as? String, !name.isEmpty, seen.insert(slug).inserted else { return nil }
            return Service(id: slug, name: name, detail: row["description"] as? String ?? "",
                           category: row["category"] as? String ?? "")
        }
    }

    /// One tap: ask for the link, open the sign-in, and follow the host until
    /// it holds the account. Only the host's word counts as connected.
    func connect(_ service: Service, repairing account: String? = nil, chat: HermesChat) async -> Bool {
        guard !linking else { return false }
        guard let scope = chat.connectorScope, services.contains(service) else {
            link = (service.id, .failed("Connect to your Hermes computer first.")); return false
        }
        let ticket = UUID(); linkTicket = ticket
        let before = Set(accounts(for: service.id).filter { $0.status == .active }.map(\.id))
        link = (service.id, .preparing)
        do {
            let reply = try await chat.connectorRPC(.connect(slug: service.id, repairing: account), scope: scope)
            guard ticket == linkTicket else { return false }
            guard let operation = ConnectorOperation(reply), let target = operation.target(service.id) else {
                link = (service.id, .failed("Hermes didn't return a sign-in page. Try again.")); return false
            }
            if target.state != .connected {
                guard let url = target.url else {
                    link = (service.id, .failed("Hermes didn't return a sign-in page. Try again.")); return false
                }
                link = (service.id, .signingIn)
                let done = await follow(operation, service: service.id, before: before, url: url,
                                        scope: scope, chat: chat, ticket: ticket)
                guard ticket == linkTicket else { return false }
                guard done else {
                    link = (service.id, .failed("\(service.name) isn't connected yet. Try again to finish signing in."))
                    await loadHosted(chat: chat)
                    return false
                }
            }
            await loadHosted(chat: chat)
            guard ticket == linkTicket else { return false }
            link = nil
            return true
        } catch {
            guard ticket == linkTicket else { return false }
            link = (service.id, .failed(ConnectorProblem.text(error)))
            return false
        }
    }

    private func follow(_ first: ConnectorOperation, service: String, before: Set<String>, url: URL,
                        scope: HermesChat.ConnectorScope, chat: HermesChat, ticket: UUID) async -> Bool {
        var operation = first
        var patience = ConnectorPatience()
        var closed: ConnectorBrowser.Ending?
        let window = Task { @MainActor in
            let ending = await browser.open(url)
            closed = ending
            return ending
        }
        defer { browser.close(); window.cancel() }
        var noticed = false
        while ticket == linkTicket, !patience.isOver() {
            if let closed, !noticed {
                noticed = true
                patience.windowClosed(closed)
                link = (service, .checking)
                _ = try? await chat.connectorRPC(.wake(operation: operation.id), scope: scope)
            }
            // The socket may drop while the provider's app is in front, and a
            // settled request can no longer be read: the accounts are the
            // answer in both cases, so a failed read only means ask again.
            if let reply = try? await chat.connectorRPC(.status(operation: operation.id), scope: scope),
               let next = ConnectorOperation(reply) {
                operation = operation.merging(next)
            } else if let held = try? await chat.connectorRPC(.accounts, scope: scope) {
                let rows = (held["accounts"] as? [[String: Any]] ?? []).compactMap(ConnectorAccount.init)
                let wanted = operation.target(service)?.connectionID
                if rows.contains(where: { $0.connector == service && $0.status == .active
                    && ($0.id == wanted || !before.contains($0.id)) }) { return true }
            }
            switch operation.target(service)?.state {
            case .connected: return true
            case .failed, .expired, .skipped, .notConnected: return false
            default: break
            }
            try? await Task.sleep(for: .seconds(closed == nil ? 2 : 1))
            if Task.isCancelled { return false }
        }
        return false
    }

    /// Removes the account at the host, then believes only a fresh read.
    func disconnect(_ account: ConnectorAccount, chat: HermesChat) async -> String? {
        guard removing == nil, let scope = chat.connectorScope else { return "Connect to your Hermes computer first." }
        removing = account.id
        defer { removing = nil }
        do { _ = try await chat.connectorRPC(.remove(account: account.id), scope: scope) }
        catch { return ConnectorProblem.text(error) }
        guard let held = try? await chat.connectorRPC(.accounts, scope: scope) else {
            return "Hermes didn't confirm the change. Refresh to check."
        }
        accounts = (held["accounts"] as? [[String: Any]] ?? []).compactMap(ConnectorAccount.init)
        return accounts.contains { $0.id == account.id && $0.isShown } ? "Hermes still lists this account." : nil
    }

    // MARK: Custom connectors

    /// Opens the server's own sign-in and follows it until the host has the grant.
    func signIn(server row: ConnectorsView.ConnectorRow, connection: HermesConnection) async -> String? {
        guard let current = currentScope(connection) else { return "Connect to your Hermes computer first." }
        let query = [URLQueryItem(name: "profile", value: current.profile)]
        func read(_ path: String, _ method: String) async -> (Int, [String: Any])? {
            guard let (data, response) = try? await connection.signedRequest(
                path: path, method: method, query: query, stored: current.server, allowRelogin: method == "GET"),
                currentScope(connection) == current else { return nil }
            return ((response as? HTTPURLResponse)?.statusCode ?? 0,
                    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        }
        guard let (code, start) = await read("api/mcp/servers/\(row.id)/auth", "POST") else {
            return "Coco couldn't start the sign-in. Try again."
        }
        if code == 409 { return "A sign-in for this connector is already open. Finish it or wait five minutes." }
        guard code == 200, let flow = start["flow_id"] as? String,
              flow.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil else {
            return "This connector doesn't offer a sign-in page."
        }
        if start["status"] as? String == "approved" { return nil }
        guard let url = (start["authorization_url"] as? String).flatMap(ConnectorOperation.signInURL) else {
            return "This connector didn't return a sign-in page."
        }
        var closed: ConnectorBrowser.Ending?
        var patience = ConnectorPatience()
        let window = Task { @MainActor in closed = await browser.open(url) }
        defer { browser.close(); window.cancel() }
        var noticed = false
        while !patience.isOver(), !Task.isCancelled {
            if let closed, !noticed { noticed = true; patience.windowClosed(closed) }
            if let (code, snapshot) = await read("api/mcp/oauth/flows/\(flow)", "GET") {
                if snapshot["status"] as? String == "approved" { return nil }
                if snapshot["status"] as? String == "error" || code == 404 { return "The sign-in didn't finish. Try again." }
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
        // Frees the host's one sign-in slot, so trying again works at once.
        _ = await read("api/mcp/oauth/flows/\(flow)", "DELETE")
        return "The sign-in didn't finish. Try again."
    }

    /// Asks the host to reach the server now. Nil tools means it could not.
    func check(server row: ConnectorsView.ConnectorRow, connection: HermesConnection) async -> Int? {
        guard let current = currentScope(connection),
              let (data, response) = try? await connection.signedRequest(
                path: "api/mcp/servers/\(row.id)/test", method: "POST",
                query: [URLQueryItem(name: "profile", value: current.profile), URLQueryItem(name: "refresh", value: "true")],
                stored: current.server, allowRelogin: false),
              currentScope(connection) == current, (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["ok"] as? Bool == true else { return nil }
        return (object["tools"] as? [Any])?.count ?? 0
    }

    func remove(server row: ConnectorsView.ConnectorRow, connection: HermesConnection) async -> Bool {
        guard let current = currentScope(connection), changing.isEmpty else { return false }
        changing.insert(row.id)
        defer { changing.remove(row.id) }
        _ = try? await connection.signedRequest(
            path: "api/mcp/servers/\(row.id)", method: "DELETE",
            query: [URLQueryItem(name: "profile", value: current.profile)], stored: current.server, allowRelogin: false)
        guard currentScope(connection) == current else { return false }
        mcpLoaded = false
        await load(connection: connection)
        return mcpLoaded && !servers.contains { $0.id == row.id }
    }
}

// MARK: - Connector catalog

struct ConnectorsView: View {
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat
    @EnvironmentObject private var store: ConnectorsStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var onBack: (() -> Void)? = nil
    @State private var tab = "Available"
    @State private var query = ""
    @State private var detail: ConnectorsStore.Service?
    @State private var device: CocoDeviceConnector?
    @State private var showCustom = false
    @State private var showMessaging = false
    @State private var problem: String?
    @State private var leaving: ConnectorAccount?
    @State private var deviceRefresh = UUID()

    struct ConnectorRow: Identifiable {
        let id: String
        let name: String
        let detail: String
        var connected: Bool
        var isServer: Bool = false
        var signsIn = false
        var removable = false
    }

    private static let featured = ["gmail", "googlecalendar", "googledrive"]
    private static let order = ["Communication", "Work management", "Files and docs", "Design and media",
                                "Commerce", "Sales and support", "Data and monitoring", "Developer"]

    private func matches(_ name: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.localizedCaseInsensitiveContains(query)
    }

    /// Only what this host can really connect, in the host's own categories.
    static func groups(_ services: [ConnectorsStore.Service]) -> [(title: String, rows: [ConnectorsStore.Service])] {
        let lead = featured.compactMap { slug in services.first { $0.id == slug } }
        let rest = Dictionary(grouping: services.filter { !featured.contains($0.id) }) {
            $0.category.isEmpty ? "More" : $0.category
        }
        let known = order.filter { rest[$0] != nil }
        let other = rest.keys.filter { !order.contains($0) }.sorted()
        return (lead.isEmpty ? [] : [("Featured", lead)]) + (known + other).map { ($0, rest[$0] ?? []) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Connectors").font(.headline).accessibilityAddTraits(.isHeader)
                GlassCircleButton(icon: "chevron.left", label: "Back") {
                    if let onBack { onBack() } else { dismiss() }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16).padding(.vertical, 16)

            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(CocoSettingsStyle.secondary)
                TextField("Search connectors", text: $query)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Search connectors")
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(CocoSettingsStyle.search, in: Capsule())
            .padding(.horizontal, 20)

            HStack(spacing: 0) {
                ForEach(["Available", "Connected"], id: \.self) { item in
                    Button { tab = item } label: {
                        Text(item).font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .selectedCapsule(tab == item, fill: Color.activitySelection)
                    }
                    .buttonStyle(.plain)
                    .accessibilitySelected(tab == item)
                }
            }
            .padding(5)
            .background(Color.activityTabs, in: Capsule())
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 18)

            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if tab == "Available" {
                        ForEach(Self.groups(store.services), id: \.title) { group in
                            let rows = group.rows.filter { matches($0.name) }
                            if !rows.isEmpty {
                                catalogGroup(group.title, rows: rows, featured: group.title == "Featured")
                            }
                        }
                    } else {
                        let held = store.services.filter { !store.accounts(for: $0.id).isEmpty && matches($0.name) }
                        if !held.isEmpty { catalogGroup("Connected", rows: held) }
                        else if store.hostedState == .ready, query.isEmpty {
                            CocoSettingsNote("Accounts you connect appear here.")
                        }
                    }
                    if store.hostedState == .loading {
                        ProgressView().frame(maxWidth: .infinity).accessibilityLabel("Loading connectors")
                    } else if case .failed(let reason) = store.hostedState {
                        CocoSettingsNote(reason)
                    }

                    if matches("Custom connectors") {
                        catalogHeading("Custom")
                        CocoSettingsGroup(fill: CocoSettingsStyle.catalog) {
                            Button { showCustom = true } label: {
                                HStack(spacing: 12) {
                                    CocoConnectorArtwork(name: "Custom connectors", symbol: "powerplug", size: 32)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Custom connectors")
                                        Text(store.loaded && !store.servers.isEmpty ? "\(store.servers.count) added" : "Add your own")
                                            .font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(CocoSettingsStyle.secondary)
                                }.padding(12).frame(minHeight: 60)
                            }.buttonStyle(.plain)
                        }
                    }

                    let devices = CocoDeviceConnector.allCases.filter { kind in
                        kind.supported && matches(kind.rawValue) && (tab == "Available" || kind.isGranted)
                    }
                    if !devices.isEmpty {
                        catalogHeading("Your Device")
                        CocoSettingsGroup(fill: CocoSettingsStyle.catalog) {
                            ForEach(devices) { kind in
                                Button { device = kind } label: {
                                    HStack(spacing: 12) {
                                        CocoConnectorArtwork(name: kind.rawValue, symbol: kind.symbol, size: 32, device: true)
                                        Text(kind.rawValue)
                                        Spacer()
                                        Text(kind.actionLabel)
                                            .foregroundStyle(kind.supported ? Color.blue : CocoSettingsStyle.secondary)
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 10)
                                    .frame(minHeight: 56).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                if kind != devices.last { CocoSettingsDivider(leading: 62) }
                            }
                        }
                        .id(deviceRefresh)
                    }

                    if matches("Messaging channels") {
                        CocoSettingsGroup(fill: CocoSettingsStyle.catalog) {
                            CocoSettingsRow(icon: "message", title: "Messaging channels", action: { showMessaging = true })
                        }
                    }

                }
                .padding(.horizontal, 20).padding(.bottom, 28)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .softVerticalScrollEdge()
            .refreshable { await refresh() }
        }
        .background(CocoSettingsStyle.page.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .sheet(item: $detail, onDismiss: { store.abandonLink() }) { row in
            consent(row)
                .presentationDetents([.large])
                .presentationCornerRadius(36)
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $device, onDismiss: { deviceRefresh = UUID() }) { kind in
            CocoDeviceConnectorDetail(kind: kind, onBack: { device = nil })
                .presentationCornerRadius(36)
        }
        .sheet(isPresented: $showCustom, onDismiss: { Task { await refresh() } }) {
            CocoCustomConnectorSettings(onBack: { showCustom = false })
                .presentationCornerRadius(36)
        }
        .sheet(isPresented: $showMessaging) {
            CocoMessagingSettings(onBack: { showMessaging = false })
                .presentationCornerRadius(36)
        }
        .task(id: chat.connectorScope) { await refresh() }
        .onChange(of: connection.server) { _, _ in
            detail = nil; store.reset(); store.resetHosted()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { deviceRefresh = UUID(); Task { await refresh() } }
        }
    }

    private func refresh() async {
        await store.load(connection: connection)
        await store.loadHosted(chat: chat)
    }

    private func actionLabel(_ row: ConnectorsStore.Service) -> String {
        if store.isConnected(row.id) { return "View" }
        return store.accounts(for: row.id).isEmpty ? "Connect" : "Reconnect"
    }

    private func catalogHeading(_ title: String) -> some View {
        Text(title).font(.body.weight(.semibold))
            .padding(.leading, 12)
            .accessibilityAddTraits(.isHeader)
    }

    private func catalogGroup(_ title: String, rows: [ConnectorsStore.Service], featured: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            catalogHeading(title)
            CocoSettingsGroup(fill: CocoSettingsStyle.catalog) {
                ForEach(rows) { row in
                    Button { detail = row } label: {
                        if featured {
                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.name).font(.body.weight(.medium))
                                    Text(row.detail)
                                        .font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 4)
                                CocoConnectorArtwork(name: row.id, symbol: Self.icon(for: row.name), size: 60)
                            }
                            .padding(16).frame(minHeight: 84)
                        } else {
                            HStack(spacing: 12) {
                                CocoConnectorArtwork(name: row.id, symbol: Self.icon(for: row.name), size: 32)
                                Text(row.name).font(.body)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 6)
                                Text(actionLabel(row))
                                    .font(.body)
                                    .foregroundStyle(Color.blue)
                            }
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .frame(minHeight: 56).contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    if !featured, row.id != rows.last?.id { CocoSettingsDivider(leading: 62) }
                }
            }
        }
    }

    private func consent(_ row: ConnectorsStore.Service) -> some View {
        let held = store.accounts(for: row.id)
        let phase = store.link?.service == row.id ? store.link?.phase : nil
        return ScrollView {
            VStack(spacing: 16) {
                CocoConnectorArtwork(name: row.id, symbol: Self.icon(for: row.name), size: 40)
                    .padding(.top, 20)
                Text(row.name).font(.title2.bold()).multilineTextAlignment(.center)
                Text(row.detail.isEmpty ? "Connect an account through Hermes" : row.detail)
                    .font(.subheadline).multilineTextAlignment(.center)
                VStack(alignment: .leading, spacing: 16) {
                    consentLine("chart.bar.xaxis", title: "Level up with " + row.name,
                                description: "Coco can read this account and act in it when your work needs it.")
                    consentLine("switch.2", title: "You choose what Coco can do",
                                description: "You review the access when you sign in. Your permission settings still apply.")
                    consentLine("eye", title: "Keep an eye on things",
                                description: "Every action appears in Activity, and you can disconnect at any time.")
                }.padding(.vertical, 12)
                CocoSettingsDivider(leading: 0)
                Text("You sign in on the service's own page. Coco never sees your password.")
                    .font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ForEach(held) { account in
                    CocoSettingsGroup {
                        CocoSettingsRow(title: account.label.isEmpty ? "Your account" : account.label,
                                        trailing: account.needsReconnect ? "Signed out" : "Connected")
                        CocoSettingsDivider()
                        if account.needsReconnect {
                            Button { connect(row, repairing: account.id) } label: { linkLabel("Reconnect") }
                                .buttonStyle(.plain).disabled(store.linking)
                            CocoSettingsDivider()
                        }
                        CocoSettingsRow(title: store.removing == account.id ? "Disconnecting…" : "Disconnect",
                                        destructive: true, action: { leaving = account })
                            .disabled(store.removing != nil || store.linking)
                    }
                }
                if case .failed(let reason) = phase {
                    Text(reason).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                } else if let problem {
                    Text(problem).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                if held.isEmpty {
                    CocoSettingsButton(title: "Connect", busyTitle: phase == .checking ? "Finishing…" : "Opening sign-in…",
                                       busy: store.linking) { connect(row) }
                }
                Button(held.isEmpty ? "Cancel" : "Done") { detail = nil }
                    .font(.body.weight(.medium)).padding(.vertical, 10)
            }
            .padding(.horizontal, 24).padding(.bottom, 32)
        }
        .background(Color.page.ignoresSafeArea())
        .alert("Disconnect \(row.name)?", isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
               presenting: leaving) { account in
            Button("Disconnect", role: .destructive) {
                Task { problem = await store.disconnect(account, chat: chat) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Coco can no longer use this account. You can connect it again later.") }
        .onAppear { problem = nil }
    }

    private func linkLabel(_ title: String) -> some View {
        Text(title).foregroundStyle(Color.blue)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .padding(.horizontal, 20).contentShape(Rectangle())
    }

    private func connect(_ row: ConnectorsStore.Service, repairing account: String? = nil) {
        problem = nil
        Task { if await store.connect(row, repairing: account, chat: chat) { detail = nil } }
    }

    private func consentLine(_ icon: String, title: String, description: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.medium))
                Text(description).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    static func icon(for id: String) -> String {
        let key = id.lowercased()
        if key.contains("whats") { return "message.fill" }
        if key.contains("telegram") { return "paperplane.fill" }
        if key.contains("mail") { return "envelope.fill" }
        if key.contains("calendar") { return "calendar" }
        if key.contains("contacts") { return "person.crop.circle.fill" }
        if key.contains("drive") || key.contains("dropbox") { return "externaldrive.fill" }
        if key.contains("sheets") { return "tablecells" }
        if key.contains("docs") || key.contains("notes") { return "doc.text.fill" }
        if key.contains("tasks") || key.contains("reminders") { return "checklist" }
        if key.contains("instagram") { return "camera.fill" }
        if key.contains("health") { return "heart.fill" }
        if key.contains("home") { return "house.fill" }
        if key.contains("github") { return "chevron.left.forwardslash.chevron.right" }
        if key.contains("zoom") { return "video.fill" }
        if key.contains("discord") { return "gamecontroller.fill" }
        if key.contains("signal") || key.contains("messenger") { return "message.fill" }
        if key.contains("slack") { return "briefcase.fill" }
        if key.contains("imessage") || key.contains("message") { return "message.fill" }
        if key.contains("phone") || key.contains("sms") { return "phone.fill" }
        return "powerplug"
    }

    static func platformRow(from row: [String: Any]) -> ConnectorRow? {
        guard let id = (row["id"] as? String) ?? (row["platform"] as? String) ?? (row["name"] as? String) else { return nil }
        let name = (row["name"] as? String) ?? (row["label"] as? String) ?? id
        let state = (row["state"] as? String) ?? (row["status"] as? String) ?? ""
        let connected = (row["connected"] as? Bool)
            ?? (row["configured"] as? Bool)
            ?? ["connected", "running", "ready", "configured", "active"].contains(state.lowercased())
        let detail = (row["description"] as? String)
            ?? (state.isEmpty ? "" : state.capitalized)
        return ConnectorRow(id: id, name: name, detail: detail, connected: connected)
    }
}

/// Real artwork for a service or an iPhone app; otherwise a neutral symbol.
struct CocoConnectorArtwork: View {
    let name: String
    let symbol: String
    let size: CGFloat
    var device = false

    var body: some View {
        if let asset = device ? BrandIcon.deviceAsset(for: name) : BrandIcon.asset(for: name) {
            BrandTile(asset: asset, size: size)
        } else {
            Image(systemName: symbol)
                .font(.system(size: size * 0.55, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: size, height: size)
                .background(CocoSettingsStyle.search, in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

/// What the agent asked for while working: the same consent, over the chat.
struct ConnectionOfferSheet: View {
    let offer: ConnectorOperation
    @EnvironmentObject private var chat: HermesChat
    @EnvironmentObject private var store: ConnectorsStore
    @State private var browser = ConnectorBrowser()
    @State private var opening: String?

    private var live: ConnectorOperation { chat.openConnectionOffer ?? offer }
    private func name(_ slug: String) -> String {
        store.services.first { $0.id == slug }?.name
            ?? slug.replacingOccurrences(of: "_mcp", with: "").replacingOccurrences(of: "_", with: " ").capitalized
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Coco needs a connection").font(.title2.bold()).padding(.top, 28)
            Text("Connect to let Coco continue with what you asked.")
                .font(.subheadline).foregroundStyle(CocoSettingsStyle.secondary)
                .multilineTextAlignment(.center)
            CocoSettingsGroup {
                ForEach(live.targets, id: \.name) { target in
                    HStack(spacing: 12) {
                        CocoConnectorArtwork(name: target.name, symbol: "powerplug", size: 32)
                        Text(name(target.name)).font(.body)
                        Spacer(minLength: 8)
                        if target.state == .connected {
                            Text("Connected").foregroundStyle(CocoSettingsStyle.secondary)
                        } else if let url = target.url {
                            Button(opening == target.name ? "Finishing…" : "Connect") {
                                opening = target.name
                                Task {
                                    _ = await browser.open(url)
                                    chat.connectionOfferReturned(live)
                                    try? await Task.sleep(for: .seconds(6))
                                    opening = nil
                                }
                            }
                            .foregroundStyle(Color.blue).disabled(opening != nil)
                        } else {
                            ProgressView()
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12).frame(minHeight: 56)
                    if target.name != live.targets.last?.name { CocoSettingsDivider(leading: 60) }
                }
            }
            Button("Not now") { browser.close(); chat.declineConnectionOffer(live) }
                .font(.body.weight(.medium)).padding(.vertical, 10)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .background(Color.page.ignoresSafeArea())
        // Swiping it away would leave the agent waiting for an answer.
        .interactiveDismissDisabled()
        .task { if store.services.isEmpty { await store.loadHosted(chat: chat) } }
        .onChange(of: live) { _, next in
            if next.targets.contains(where: { $0.name == opening && $0.state == .connected }) { browser.close() }
        }
        .onDisappear { browser.close() }
    }
}

private struct CocoCustomConnectorSettings: View {
    let onBack: () -> Void
    @EnvironmentObject private var store: ConnectorsStore
    @EnvironmentObject private var connection: HermesConnection
    @State private var adding = false
    @State private var open: ConnectorsView.ConnectorRow?

    var body: some View {
        CocoSettingsPage(title: "Custom connectors", onBack: onBack, onAdd: { adding = true }) {
            if !store.loaded {
                if connection.state == .connected {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    CocoSettingsNote("Connect to your Hermes computer to see your custom connectors.")
                }
            } else if store.servers.isEmpty {
                CocoSettingsNote("Add a service of your own by its web address.")
            } else {
                CocoSettingsGroup {
                    ForEach(store.servers) { row in
                        Button { open = row } label: {
                            HStack(spacing: 12) {
                                CocoConnectorArtwork(name: row.id, symbol: "powerplug", size: 32)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.name).font(.body)
                                    Text(row.detail).font(.footnote)
                                        .foregroundStyle(CocoSettingsStyle.secondary).lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Text(row.connected ? "On" : "Off").foregroundStyle(CocoSettingsStyle.secondary)
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(CocoSettingsStyle.secondary).accessibilityHidden(true)
                            }
                            .padding(.horizontal, 16).padding(.vertical, 12)
                            .frame(minHeight: 56).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if row.id != store.servers.last?.id { CocoSettingsDivider(leading: 60) }
                    }
                }
            }
            CocoSettingsButton(title: "Add custom connector", enabled: connection.state == .connected) { adding = true }
        }
        .sheet(isPresented: $adding, onDismiss: { Task { store.reset(); await store.load(connection: connection) } }) {
            AddServerView()
        }
        .sheet(item: $open) { row in
            CocoCustomConnectorDetail(id: row.id, onBack: { open = nil }).presentationCornerRadius(36)
        }
        .task { await store.load(connection: connection) }
        .onChange(of: connection.server) { _, _ in store.reset(); Task { await store.load(connection: connection) } }
    }
}

private struct CocoCustomConnectorDetail: View {
    let id: String
    let onBack: () -> Void
    @EnvironmentObject private var store: ConnectorsStore
    @EnvironmentObject private var connection: HermesConnection
    @State private var working: String?
    @State private var result: String?
    @State private var confirming = false

    var body: some View {
        CocoSettingsPage(title: "Custom connector", onBack: onBack) {
            if let row = store.servers.first(where: { $0.id == id }) {
                VStack(spacing: 12) {
                    CocoConnectorArtwork(name: row.id, symbol: "powerplug", size: 60)
                    Text(row.name).font(.title2.bold()).multilineTextAlignment(.center)
                    Text(row.detail).font(.subheadline).foregroundStyle(CocoSettingsStyle.secondary)
                        .multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity)
                CocoSettingsGroup {
                    CocoSettingsToggle(title: "Use this connector", isOn: Binding(
                        get: { row.connected },
                        set: { value in run("toggle") {
                            await store.setServerEnabled(row, enabled: value, connection: connection)
                                ? nil : "The change didn't save. Try again."
                        }}))
                    CocoSettingsDivider()
                    CocoSettingsRow(title: "Check connection", trailing: working == "check" ? "Checking…" : nil, action: {
                        run("check") {
                            guard let tools = await store.check(server: row, connection: connection) else {
                                return row.signsIn ? "Hermes couldn't reach it. You may need to sign in."
                                    : "Hermes couldn't reach it."
                            }
                            return tools == 1 ? "Working, with 1 tool." : "Working, with \(tools) tools."
                        }
                    })
                    if row.signsIn {
                        CocoSettingsDivider()
                        CocoSettingsRow(title: "Sign in", trailing: working == "signin" ? "Opening…" : nil, action: {
                            run("signin") { await store.signIn(server: row, connection: connection) ?? "Signed in." }
                        })
                    }
                    if row.removable {
                        CocoSettingsDivider()
                        CocoSettingsRow(title: "Remove", destructive: true, action: { confirming = true })
                    }
                }.disabled(working != nil)
                if let result { CocoSettingsNote(result) }
                if !row.removable { CocoSettingsNote("This connector came with a plugin. Remove the plugin to remove it.") }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .alert("Remove this connector?", isPresented: $confirming) {
            Button("Remove", role: .destructive) {
                guard let row = store.servers.first(where: { $0.id == id }) else { return }
                run("remove") {
                    if await store.remove(server: row, connection: connection) { onBack(); return nil }
                    return "It couldn't be removed. Try again."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Coco can no longer use it.") }
    }

    private func run(_ name: String, _ work: @escaping @MainActor () async -> String?) {
        guard working == nil else { return }
        working = name; result = nil
        Task { result = await work(); working = nil }
    }
}

// MARK: - User-authorized device connectors

enum CocoDeviceConnector: String, CaseIterable, Identifiable {
    case calendar = "Calendar", contacts = "Contacts", reminders = "Reminders"
    case health = "Health", home = "Home", notes = "Notes", mail = "Mail"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .calendar: "calendar"
        case .contacts: "person.crop.circle"
        case .reminders: "checklist"
        case .health: "heart.fill"
        case .home: "house.fill"
        case .notes: "note.text"
        case .mail: "envelope.fill"
        }
    }
    var supported: Bool {
        switch self {
        case .calendar, .contacts, .reminders: true
        case .health: HKHealthStore.isHealthDataAvailable()
        case .home, .notes, .mail: false
        }
    }
    var isGranted: Bool {
        switch self {
        case .calendar: return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        case .reminders: return EKEventStore.authorizationStatus(for: .reminder) == .fullAccess
        case .contacts:
            let status = CNContactStore.authorizationStatus(for: .contacts)
            return status == .authorized || status == .limited
        // HealthKit does not disclose read-authorization decisions.
        case .health, .home, .notes, .mail: return false
        }
    }
    var actionLabel: String {
        if !supported { return "Unavailable" }
        if self == .health { return "Manage" }
        return isGranted ? "View" : "Connect"
    }
}

/// Shared read-only reader. Callers must decide when to ask for or use device access.
@MainActor
struct CocoLocalSteps {
    private let store = HKHealthStore()

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    func total(from start: Date, to end: Date, checkAccess: () throws -> Void = {}) async throws -> Int? {
        guard Self.isAvailable, start < end,
              let type = HKQuantityType.quantityType(forIdentifier: .stepCount) else { return nil }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        return try await CocoDeviceRead<Int?>.run { finish in
            try checkAccess()
            let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: predicate, options: .cumulativeSum) { @Sendable _, stats, error in
                if let error { finish(.failure(error)); return }
                let total = stats?.sumQuantity()?.doubleValue(for: .count())
                finish(.success(total.flatMap { $0 >= 0 ? Int(exactly: $0.rounded()) : nil }))
            }
            store.execute(query)
            return { store.stop(query) }
        }
    }
}

/// Device-only reads, not a Feed setting, preview, or wire format. The caller must
/// consult current Feed authority for the requested family in its captured scope
/// (and return false if that scope changes). OS permission alone is not authority.
/// Notes is not supported; see the Connectors page.
@MainActor
enum CocoLocalFeedCollector {
    enum Family: Sendable { case healthSteps, calendar, reminders }

    enum Failure: Error, Equatable {
        case notAuthorizedForFeed, notReadableOnDevice, unavailable, timedOut
    }

    struct Event: Sendable {
        let title: String
        let start: Date
        let end: Date
        let isAllDay: Bool
    }

    struct Reminder: Sendable {
        let title: String
        // Preserve date-only and floating due dates without assuming a time zone.
        let due: DateComponents
    }

    struct Batch<Row: Sendable>: Sendable {
        let window: DateInterval
        let rows: [Row]
        let isTruncated: Bool
    }

    enum Evidence: Sendable {
        case healthSteps(total: Int, window: DateInterval)
        case calendar(Batch<Event>)
        case reminders(Batch<Reminder>)
    }

    struct Summary: Sendable {
        let collectedAt: Date
        let expiresAt: Date
        private let deadline: ContinuousClock.Instant
        private let value: Evidence
        private let checkAccess: AccessCheck

        fileprivate init(_ value: Evidence, collectedAt: Date, started: ContinuousClock.Instant,
                         checkAccess: @escaping AccessCheck) {
            self.value = value
            self.collectedAt = collectedAt
            self.checkAccess = checkAccess
            expiresAt = collectedAt.addingTimeInterval(600)
            deadline = started.advanced(by: .seconds(600))
        }

        /// No persistence or renewal. A backwards wall clock cannot extend the lease.
        @MainActor var evidence: Evidence? {
            guard Date() < expiresAt, ContinuousClock.now < deadline,
                  (try? checkAccess()) != nil else { return nil }
            return value
        }
    }

    fileprivate typealias AccessCheck = @MainActor @Sendable () throws -> Void
    private nonisolated static let rowLimit = 20
    private static var calendarReadActive = false

    static func collect(
        _ family: Family,
        isAuthorized: @escaping @MainActor @Sendable (Family) -> Bool
    ) async throws -> Summary {
        let checkAccess: AccessCheck = {
            try Task.checkCancellation()
            guard isAuthorized(family) else { throw Failure.notAuthorizedForFeed }
            switch family {
            case .healthSteps:
                // HealthKit intentionally does not disclose read authorization.
                guard CocoLocalSteps.isAvailable else { throw Failure.notReadableOnDevice }
            case .calendar:
                guard CocoDeviceConnector.calendar.isGranted else { throw Failure.notReadableOnDevice }
            case .reminders:
                guard CocoDeviceConnector.reminders.isGranted else { throw Failure.notReadableOnDevice }
            }
        }

        try checkAccess()
        let started = ContinuousClock.now
        let now = Date()
        let calendar = Calendar.current
        let evidence: Evidence
        do {
            switch family {
            case .healthSteps:
                let start = calendar.startOfDay(for: now)
                guard let steps = try await CocoLocalSteps().total(from: start, to: now, checkAccess: checkAccess) else {
                    throw Failure.unavailable // Not zero, and not proof of denial.
                }
                evidence = .healthSteps(total: steps, window: DateInterval(start: start, end: now))
            case .calendar:
                guard let end = calendar.date(byAdding: .day, value: 7, to: now) else {
                    throw Failure.unavailable
                }
                evidence = .calendar(try await events(in: DateInterval(start: now, end: end), checkAccess: checkAccess))
            case .reminders:
                let today = calendar.startOfDay(for: now)
                guard let start = calendar.date(byAdding: .day, value: -7, to: today),
                      let end = calendar.date(byAdding: .day, value: 8, to: today) else {
                    throw Failure.unavailable
                }
                evidence = .reminders(try await reminders(dueIn: DateInterval(start: start, end: end), checkAccess: checkAccess))
            }
        } catch {
            try checkAccess()
            if let failure = error as? Failure { throw failure }
            // Do not export SDK error payloads (or partial results).
            throw Failure.unavailable
        }

        try checkAccess()
        return Summary(evidence, collectedAt: now, started: started, checkAccess: checkAccess)
    }

    private static func events(in window: DateInterval, checkAccess: @escaping AccessCheck) async throws -> Batch<Event> {
        try await CocoDeviceRead<Batch<Event>>.run { finish in
            try checkAccess()
            // A synchronous enumeration can outlast the caller's deadline.
            // Keep at most one worker, even after it has been cancelled.
            guard !calendarReadActive else { throw Failure.unavailable }
            calendarReadActive = true
            let worker = Task.detached(priority: .utility) {
                let result: Result<Batch<Event>, Error>
                do {
                    try await checkAccess()
                    result = .success(try readEvents(in: window))
                } catch { result = .failure(error) }
                await calendarReadEnded()
                finish(result)
            }
            return { worker.cancel() }
        }
    }

    private static func calendarReadEnded() { calendarReadActive = false }

    private nonisolated static func readEvents(in window: DateInterval) throws -> Batch<Event> {
        try Task.checkCancellation()
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else {
            throw Failure.notReadableOnDevice
        }
        let store = EKEventStore()
        let predicate = store.predicateForEvents(withStart: window.start, end: window.end, calendars: nil)
        var rows: [Event] = []
        var inspected = 0
        var truncated = false
        store.enumerateEvents(matching: predicate) { event, stop in
            if Task.isCancelled || inspected == rowLimit {
                truncated = true
                stop.pointee = true
                return
            }
            inspected += 1
            guard let start = event.startDate, let end = event.endDate, start <= end,
                  let title = slimTitle(event.title) else { return }
            rows.append(Event(title: title, start: start, end: end, isAllDay: event.isAllDay))
        }
        try Task.checkCancellation()
        // EventKit does not promise that a capped enumeration is the earliest set.
        return Batch(window: window, rows: rows.sorted { $0.start < $1.start }, isTruncated: truncated)
    }

    /// Only incomplete reminders due in this explicit window (no undated backlog).
    private static func reminders(dueIn window: DateInterval, checkAccess: AccessCheck) async throws -> Batch<Reminder> {
        try await CocoDeviceRead<Batch<Reminder>>.run { finish in
            try checkAccess()
            let store = EKEventStore()
            let predicate = store.predicateForIncompleteReminders(
                withDueDateStarting: window.start, ending: window.end, calendars: nil)
            let token = store.fetchReminders(matching: predicate) { @Sendable reminders in
                guard let reminders else { finish(.failure(Failure.unavailable)); return }
                let rows = reminders.prefix(rowLimit).compactMap { reminder -> Reminder? in
                    guard !reminder.isCompleted, let due = reminder.dueDateComponents,
                          due.year != nil, due.month != nil, due.day != nil,
                          let title = slimTitle(reminder.title) else { return nil }
                    return Reminder(title: title, due: due)
                }
                // EventKit's reminder API provides a date predicate but no row limit.
                finish(.success(Batch(window: window, rows: rows, isTruncated: reminders.count > rowLimit)))
            }
            return { store.cancelFetchRequest(token) }
        }
    }

    private nonisolated static func slimTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        let bounded = String(String.UnicodeScalarView(title.unicodeScalars.prefix(80)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return bounded.isEmpty ? nil : bounded
    }
}

/// Host wire payload for on-device Health aggregates (device_health v1).
/// Health lives on this phone, not in a server account: the collector
/// reads HealthKit locally under Feed authority, and only this bounded
/// aggregate -- never raw samples -- syncs to the host. The summary's
/// 10-minute lease is re-checked here, so an expired or revoked read
/// encodes to nil instead of syncing stale health data.
struct CocoDeviceHealthPayload: Encodable, Equatable, Sendable {
    struct Metric: Encodable, Equatable, Sendable {
        let metric: String
        let value: Int
        let unit: String
        let period: String
    }

    let version: Int
    let collectedAt: String
    let windowStart: String
    let windowEnd: String
    let metrics: [Metric]

    enum CodingKeys: String, CodingKey {
        case version
        case collectedAt = "collected_at"
        case windowStart = "window_start"
        case windowEnd = "window_end"
        case metrics
    }

    @MainActor
    init?(_ summary: CocoLocalFeedCollector.Summary) {
        guard case .healthSteps(let total, let window) = summary.evidence,
              total >= 0 else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        version = 1
        collectedAt = formatter.string(from: summary.collectedAt)
        windowStart = formatter.string(from: window.start)
        windowEnd = formatter.string(from: window.end)
        metrics = [Metric(metric: "steps", value: total,
                          unit: "count", period: "today")]
    }
}

/// Callback-to-async bridge for native reads. Normal completion, cancellation
/// and timeout settle on one actor; late SDK callbacks cannot resume twice.
@MainActor
private final class CocoDeviceRead<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var stop: (() -> Void)?

    static func run(
        timeout: Duration = .seconds(5),
        _ start: (@escaping @Sendable (Result<Value, Error>) -> Void) throws -> (() -> Void)
    ) async throws -> Value {
        let read = CocoDeviceRead()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let timer = Task {
            do { try await ContinuousClock().sleep(until: deadline) }
            catch { return }
            read.finish(.failure(CocoLocalFeedCollector.Failure.timedOut), stopRead: true)
        }
        defer { timer.cancel() }
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                read.continuation = continuation
                do {
                    read.stop = try start { result in
                        Task { @MainActor in
                            if ContinuousClock.now >= deadline {
                                read.finish(.failure(CocoLocalFeedCollector.Failure.timedOut), stopRead: true)
                            } else {
                                read.finish(result, stopRead: false)
                            }
                        }
                    }
                } catch { read.finish(.failure(error), stopRead: false) }
            }
        } onCancel: {
            Task { @MainActor in read.finish(.failure(CancellationError()), stopRead: true) }
        }
        try Task.checkCancellation()
        return value
    }

    private func finish(_ result: Result<Value, Error>, stopRead: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        let cancel = stop
        stop = nil
        if stopRead { cancel?() }
        continuation.resume(with: result)
    }
}

private struct CocoDeviceConnectorDetail: View {
    let kind: CocoDeviceConnector
    let onBack: () -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var eventStore = EKEventStore()
    @State private var contactStore = CNContactStore()
    @State private var healthStore = HKHealthStore()
    @State private var preview: String?
    @State private var busy = false
    @State private var problem: String?
    @State private var healthRequested = false
    @State private var refreshID = UUID()

    var body: some View {
        CocoSettingsPage(title: kind.rawValue, onBack: onBack) {
            VStack(spacing: 12) {
                CocoConnectorArtwork(name: kind.rawValue, symbol: kind.symbol, size: 60, device: true)
                Text(kind.rawValue).font(.title2.bold())
                Text(description).font(.subheadline)
                    .foregroundStyle(CocoSettingsStyle.secondary)
                    .multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity)
            if kind.supported {
                CocoSettingsGroup {
                    CocoSettingsRow(title: "Device access", trailing: statusLabel)
                    CocoSettingsDivider()
                    Button { Task { await requestAccess() } } label: {
                        Text(kind == .health ? "Request Health access" : "Request access")
                            .foregroundStyle(Color.blue)
                            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                            .padding(.horizontal, 20)
                    }.buttonStyle(.plain).disabled(busy)
                    CocoSettingsDivider()
                    CocoSettingsRow(title: "Manage in iOS Settings", action: {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    })
                }
                .id(refreshID)
                if kind.isGranted || kind == .health {
                    Button {
                        Task { await readPreview() }
                    } label: {
                        Text(busy ? "Working…" : "Preview on this iPhone")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(AppearanceGradient.primary, in: Capsule())
                    }.buttonStyle(.plain).disabled(busy)
                }
                if let preview {
                    CocoSettingsGroup(title: "Local preview") {
                        Text(preview).font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled).padding(20)
                    }
                    if kind != .health {
                        Button("Copy for chat") {
                            // Only an explicit user action can move this preview
                            // outside the view. Local-only, expiring clipboard.
                            UIPasteboard.general.setItems(
                                [[UTType.plainText.identifier: preview]],
                                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                        }
                        CocoSettingsNote("Review the preview first. Paste it into a chat only if you choose to share it with your Hermes host and model provider.")
                    } else {
                        CocoSettingsNote("Health data stays on this device. No automatic transfer to Hermes or a model provider is implemented.")
                    }
                }
            } else {
                CocoSettingsNote(description)
                CocoSettingsNote("You can still configure a compatible host connector from Custom connectors. Coco does not request private Apple entitlements or scrape other apps.")
            }
            if let problem { CocoSettingsNote(problem) }
            if busy { ProgressView().frame(maxWidth: .infinity) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { preview = nil; refreshID = UUID() }
            else { preview = nil }
        }
        .onDisappear { preview = nil }
    }

    private var description: String {
        switch kind {
        case .calendar: "Authorize calendar access and preview upcoming events. Your calendar is never automatically uploaded."
        case .contacts: "Authorize contacts, including limited access, and preview names. No address book is sent automatically."
        case .reminders: "Authorize reminders and preview incomplete tasks on this iPhone."
        case .health: "Request read-only step-count access through HealthKit. Your health information remains local."
        case .home: "HomeKit management and an authenticated Hermes device bridge are not implemented."
        case .notes: "Apple Notes has no public general-purpose iOS API for reading the Notes database. Use an explicit share or a compatible host MCP connector."
        case .mail: "iOS does not grant third-party apps access to the Apple Mail inbox. Connect the mail provider directly, or use a compatible host MCP connector."
        }
    }

    private var statusLabel: String {
        if kind == .health { return healthRequested ? "Review in Health" : "Not verified" }
        if kind.isGranted { return kind == .contacts && CNContactStore.authorizationStatus(for: .contacts) == .limited ? "Limited" : "Allowed" }
        switch kind {
        case .calendar, .reminders:
            let entity: EKEntityType = kind == .calendar ? .event : .reminder
            let status = EKEventStore.authorizationStatus(for: entity)
            if status == .denied || status == .restricted { return "Denied" }
            if status == .writeOnly { return "Write only" }
            return "Not authorized"
        case .contacts:
            let status = CNContactStore.authorizationStatus(for: .contacts)
            return status == .denied || status == .restricted ? "Denied" : "Not authorized"
        default: return "Unavailable"
        }
    }

    private func requestAccess() async {
        guard !busy else { return }
        busy = true; problem = nil; preview = nil
        defer { busy = false; refreshID = UUID() }
        do {
            switch kind {
            case .calendar: _ = try await eventStore.requestFullAccessToEvents()
            case .reminders: _ = try await eventStore.requestFullAccessToReminders()
            case .contacts: _ = try await contactStore.requestAccess(for: .contacts)
            case .health:
                guard HKHealthStore.isHealthDataAvailable(),
                      let steps = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
                    problem = "HealthKit is unavailable on this device."; return
                }
                try await healthStore.requestAuthorization(toShare: [], read: [steps])
                healthRequested = true
                // Successful presentation does not prove read permission.
            default: break
            }
            if kind != .health && !kind.isGranted { problem = "No readable access was granted. Review iOS Settings." }
        } catch { problem = "iOS could not complete authorization. Check the app's permissions and signing capabilities." }
    }

    private func readPreview() async {
        guard !busy else { return }
        guard kind.isGranted || kind == .health else { problem = "Authorize access before reading."; return }
        busy = true; preview = nil; problem = nil
        defer { busy = false }
        do {
            let result: String
            switch kind {
            case .calendar:
                let start = Date(), end = start.addingTimeInterval(7 * 86400)
                let events = eventStore.events(matching: eventStore.predicateForEvents(withStart: start, end: end, calendars: nil))
                    .sorted { $0.startDate < $1.startDate }.prefix(30)
                result = events.map {
                    $0.startDate.formatted(date: .abbreviated, time: .shortened) + " — " + ($0.title ?? "Untitled event")
                }.joined(separator: "\n")
            case .reminders:
                let predicate = eventStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
                result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                    eventStore.fetchReminders(matching: predicate) { rows in
                        guard let rows else {
                            continuation.resume(throwing: NSError(domain: "CocoDevice", code: 1)); return
                        }
                        continuation.resume(returning: rows.prefix(30).map { $0.title ?? "Untitled reminder" }.joined(separator: "\n"))
                    }
                }
            case .contacts:
                var names: [String] = []
                let request = CNContactFetchRequest(keysToFetch: [CNContactGivenNameKey as CNKeyDescriptor,
                                                                  CNContactFamilyNameKey as CNKeyDescriptor])
                try contactStore.enumerateContacts(with: request) { contact, stop in
                    names.append([contact.givenName, contact.familyName].filter { !$0.isEmpty }.joined(separator: " "))
                    if names.count >= 30 { stop.pointee = true }
                }
                result = names.joined(separator: "\n")
            case .health:
                let end = Date(), start = Calendar.current.startOfDay(for: end)
                if let total = try await CocoLocalSteps().total(from: start, to: end) {
                    result = "Today's steps: " + total.formatted()
                } else {
                    result = "No readable step samples returned. This does not establish whether read access was granted."
                }
            default: return
            }
            guard !Task.isCancelled, scenePhase == .active, kind.isGranted || kind == .health else { return }
            preview = result.isEmpty ? "No records returned in this preview." : result
        } catch { problem = "The device could not read this preview. No data has been sent." }
    }
}
