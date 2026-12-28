import SwiftUI

/// Archived conversations for the current profile: paged from the host,
/// searchable, restorable in one tap, and permanently deletable only after
/// confirmation. Pinned rows are protected by the host's `keep_pinned` refusal.
struct ArchivedSessionsView: View {
    let onBack: () -> Void
    var onOpenChat: () -> Void = {}
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat
    @StateObject private var store = SessionOrganizationStore()
    @State private var query = ""
    @State private var deleteTarget: OrganizedSession?
    @State private var notice: String?
    @State private var restored: Set<String> = []

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// With a query, server hits that are archived (or loaded rows whose
    /// title matches, when the host search was unavailable).
    private var visible: [OrganizedSession] {
        guard !trimmedQuery.isEmpty else { return store.archived }
        switch store.searchOrigin {
        case .server:
            let known = Dictionary(store.archived.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return store.searchResults.filter(\.archived).map { hit in
                known[hit.id] ?? OrganizedSession(id: hit.id, title: hit.title, lastActive: hit.lastActive,
                                                  messageCount: 0, isActive: false, pinned: false,
                                                  archived: true, lineageRoot: hit.lineageRoot,
                                                  preview: hit.snippet)
            }
        case .local, .none:
            return store.archived.filter { $0.title.localizedCaseInsensitiveContains(trimmedQuery) }
        }
    }

    var body: some View {
        CocoSettingsPage(title: "Archived chats", onBack: onBack) {
            searchField
            content
            footerNotes
        }
        .task { await bindAndLoad() }
        .onChange(of: connection.server) { _, _ in Task { await bindAndLoad() } }
        .onChange(of: connection.state) { _, _ in Task { await bindAndLoad() } }
        .task(id: trimmedQuery) {
            guard !trimmedQuery.isEmpty else { store.clearSearch(); return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await store.search(trimmedQuery, fallback: [])
        }
        .alert("Delete this chat for good?", isPresented: Binding(
            get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })) {
            Button("Cancel", role: .cancel) { deleteTarget = nil }
            Button("Delete", role: .destructive) {
                if let target = deleteTarget { Task { await delete(target) } }
                deleteTarget = nil
            }
        } message: {
            Text("This permanently deletes the chat on the Mac. It cannot be restored.")
        }
        .alert("Couldn't finish", isPresented: Binding(
            get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) { notice = nil }
        } message: {
            Text(notice ?? "")
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(CocoSettingsStyle.secondary)
                .accessibilityHidden(true)
            TextField("Search archived chats", text: $query)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("archived.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(CocoSettingsStyle.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
        .background(CocoSettingsStyle.search, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    @ViewBuilder
    private var content: some View {
        let rows = visible
        if rows.isEmpty {
            CocoSettingsGroup {
                CocoSettingsRow(title: emptyTitle)
            }
        } else {
            CocoSettingsGroup(title: groupTitle) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    ArchivedSessionRow(
                        row: row,
                        busy: store.pendingIDs.contains(row.id),
                        restore: { Task { await restore(row) } },
                        open: { open(row) },
                        delete: { deleteTarget = row })
                    if index + 1 < rows.count { CocoSettingsDivider() }
                }
            }
        }
        if trimmedQuery.isEmpty, store.archivedNext != nil {
            Button {
                Task { await store.loadArchived(reset: false) }
            } label: {
                Text(store.archivedState == .loading ? "Loading…" : "Load more")
                    .font(.body.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.plain)
            .background(CocoSettingsStyle.group, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .disabled(store.archivedState == .loading || connection.state != .connected)
            .accessibilityHint("Loads the next page of archived chats")
            .accessibilityIdentifier("archived.loadMore")
        }
    }

    private var groupTitle: String {
        if !trimmedQuery.isEmpty { return store.searchOrigin == .local ? "Matching titles" : "Results" }
        if let total = store.archivedTotal { return "\(store.archived.count) of \(total)" }
        return "Archived"
    }

    private var emptyTitle: String {
        if connection.state != .connected { return "Offline" }
        if case .offline = store.archivedState { return "Offline" }
        if !trimmedQuery.isEmpty {
            return store.searchState == .loading ? "Searching…" : "No archived chats match"
        }
        switch store.archivedState {
        case .idle, .loading: return "Loading archived chats…"
        case .failed: return "Archived chats could not be loaded"
        case .offline: return "Offline"
        case .loaded: return "No archived chats"
        }
    }

    @ViewBuilder
    private var footerNotes: some View {
        switch store.archivedState {
        case .failed(let reason): CocoSettingsNote(reason + " No chats have been changed.")
        case .offline(let reason): CocoSettingsNote(reason)
        default: EmptyView()
        }
        if !trimmedQuery.isEmpty, store.searchOrigin == .local {
            CocoSettingsNote("The host's search was unavailable, so only loaded titles were matched.")
        }
        if store.archivedState != .loading {
            Button("Refresh archived chats") { Task { await store.loadArchived(reset: true) } }
                .disabled(connection.state != .connected)
                .frame(maxWidth: .infinity)
        }
        CocoSettingsNote("Restoring returns a chat to the sidebar. Pinned chats cannot be deleted here; unpin them first.")
    }

    private func bindAndLoad() async {
        guard connection.state == .connected else {
            store.bind(scope: chat.organizationScope, transport: nil)
            return
        }
        let before = store.scope
        store.bind(scope: chat.organizationScope, transport: chat.organizationTransport())
        if before != store.scope || store.archivedState == .idle {
            await store.loadArchived(reset: true)
        }
    }

    private func restore(_ row: OrganizedSession) async {
        let outcome = await store.unarchive(row.id, facts: chat.organizationFacts(for: row.id))
        switch outcome {
        case .done, .absent:
            UIAccessibility.post(notification: .announcement, argument: "Restored \(row.title)")
            chat.refreshSessions()
        case .blocked(let why), .refused(let why): notice = "Could not restore this chat. " + why
        case .stale: break
        }
    }

    private func delete(_ row: OrganizedSession) async {
        let outcome = await store.deletePermanently(row.id, facts: chat.organizationFacts(for: row.id))
        switch outcome {
        case .done, .absent:
            UIAccessibility.post(notification: .announcement, argument: "Deleted \(row.title)")
        case .blocked(let why), .refused(let why):
            notice = "Could not delete this chat. " + why
            await store.loadArchived(reset: true)
        case .stale: break
        }
    }

    private func open(_ row: OrganizedSession) {
        chat.switchSession(to: row.id)
        onOpenChat()
    }
}

private struct ArchivedSessionRow: View {
    let row: OrganizedSession
    let busy: Bool
    let restore: () -> Void
    let open: () -> Void
    let delete: () -> Void

    private static let formatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private var subtitle: String? {
        var parts: [String] = []
        if let date = row.lastActive { parts.append(Self.formatter.localizedString(for: date, relativeTo: Date())) }
        if row.pinned { parts.append("Pinned") }
        if let preview = row.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            parts.append(preview)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title).font(.body).foregroundStyle(Color.primary).lineLimit(2)
                    if let subtitle {
                        Text(subtitle).font(.footnote)
                            .foregroundStyle(CocoSettingsStyle.secondary)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens this archived chat")

            if busy {
                ProgressView().accessibilityLabel("Working")
            } else {
                Button("Restore", action: restore)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityLabel("Restore \(row.title)")
                    .accessibilityIdentifier("archived.restore")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(minHeight: 56)
        .disabled(busy)
        .contextMenu {
            Button("Restore", systemImage: "arrow.uturn.backward", action: restore)
            Button("Open", systemImage: "bubble.left", action: open)
            Button("Delete permanently", systemImage: "trash", role: .destructive, action: delete)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Restore", restore)
        .accessibilityAction(named: "Delete permanently", delete)
    }
}
