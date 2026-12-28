import SwiftUI

/// The local history filter must not claim that there are no results while
/// the authoritative list is still loading or its refresh failed.
enum SidebarSearchPresentation {
    static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func emptyText(query: String, status: SessionsStatus) -> String {
        switch status {
        case .idle, .loading: return "Loading chats…"
        case .failed(let reason): return "Couldn't load chats. " + reason
        case .loaded: return normalized(query).isEmpty ? "No chats yet" : "No chats match"
        }
    }
}

/// Pure sidebar organization rules, kept out of the view for testing.
enum SidebarOrganization {
    /// Shorter queries stay on the phone's own title filter.
    static let minimumServerQuery = 2

    static func filtered(_ rows: [HermesSessionRow], project: String?,
                         membership: [String: String]) -> [HermesSessionRow] {
        guard let project else { return rows }
        return rows.filter { membership[$0.id] == project }
    }

    /// Server hits that add something: not already listed, not archived,
    /// not Main Chat, and answering the query that is on screen now.
    static func historyHits(_ hits: [SessionSearchHit], origin: SearchOrigin, query: String,
                            organizerQuery: String, shown: Set<String>,
                            excluded: (String) -> Bool) -> [SessionSearchHit] {
        guard origin == .server, !query.isEmpty, query == organizerQuery else { return [] }
        var roots = Set<String>()
        return hits.filter { hit in
            guard !hit.archived, !shown.contains(hit.id), !excluded(hit.id),
                  !hit.title.hasPrefix(HermesChat.mainChatTitle) else { return false }
            return roots.insert(hit.lineageRoot).inserted
        }
    }
}

struct SidePanel: View {
    @Binding var tab: AppTab
    @Binding var showSettings: Bool
    @EnvironmentObject private var chat: HermesChat
    @State private var renameTarget: HermesSessionRow?
    @State private var renameText = ""
    @State private var deleteTarget: HermesSessionRow?
    @State private var query = ""
    @StateObject private var organizer = SessionOrganizationStore()
    @State private var moveTarget: HermesSessionRow?
    @State private var projectFilter: String?
    @FocusState private var searchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var isOpen = true
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    let close: () -> Void
    var onNewChat: () -> Void = {}
    var onSelectSession: (String) -> Void = { _ in }
    var onOpenConnectors: () -> Void = {}
    var onOpenSkills: () -> Void = {}
    var onOpenToolsets: () -> Void = {}
    var onOpenUsage: () -> Void = {}

    /// The chats, narrowed by the search field.
    /// An empty list says why: still loading, refused, or really empty.
    private var emptyText: String {
        SidebarSearchPresentation.emptyText(query: query, status: chat.sessionsStatus)
    }

    private var sessions: [HermesSessionRow] {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-sidebarAppearanceFixture") {
            // Deliberately empty space behind the footer for pixel-level
            // testing of the actual native scroll-edge effect.
            if ProcessInfo.processInfo.arguments.contains("-offlineChromeFixture"),
               ProcessInfo.processInfo.arguments.contains("-sidebarEmptyAppearanceFixture") {
                return []
            }
            return (1...18).map { index in
                HermesSessionRow(id: "fixture-\(index)",
                                 title: index == 1 ? "A selected conversation with a long title that must truncate" : "Conversation \(index)",
                                 source: "fixture", messageCount: 1, lastActive: nil, isActive: false, pinned: false)
            }
        }
        #endif
        let all = SidebarOrganization.filtered(
            chat.sessions.filter { !chat.isMainChat($0.id) && !$0.title.hasPrefix(HermesChat.mainChatTitle) },
            project: projectFilter, membership: organizer.membership)
        let trimmed = SidebarSearchPresentation.normalized(query)
        guard !trimmed.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(trimmed) }
    }

    /// Pinned chats lead the list; the rest keep the host's recent order.
    private var pinnedSessions: [HermesSessionRow] { sessions.filter(\.pinned) }
    private var otherSessions: [HermesSessionRow] { sessions.filter { !$0.pinned } }

    /// Host search hits for history the title filter cannot see (message
    /// content, older chats). Archived chats live in Settings.
    private var historyHits: [SessionSearchHit] {
        SidebarOrganization.historyHits(organizer.searchResults, origin: organizer.searchOrigin,
                                        query: SidebarSearchPresentation.normalized(query),
                                        organizerQuery: organizer.searchQuery,
                                        shown: Set(sessions.map(\.id)),
                                        excluded: { chat.isMainChat($0) })
    }

    private var filterProjects: [OrganizationProject] {
        organizer.projects.filter { $0.assignable && $0.sessionIDs.contains(where: { id in chat.sessions.contains { $0.id == id } }) }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Hermes").font(.system(size: 24, weight: .semibold))
                        .padding(.bottom, 27)

                    SectionHeading(title: "TABS")
                    ForEach(AppTab.allCases) { item in
                        let selected = item == .chat ? (tab == .chat && chat.isMainChat(chat.currentKey)) : tab == item
                        Button {
                            // The first row is the bot's real Main Chat: it opens
                            // that conversation, not whichever one is showing.
                            if item == .chat { chat.openMainChat() }
                            withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { tab = item }
                            close()
                        } label: {
                            row(icon: item.icon, title: item.title,
                                weight: item == .chat ? Self.weight(running: chat.isMainRunning, unread: chat.mainUnread) : nil)
                                .selectedBackground(selected, in: RoundedRectangle(cornerRadius: 20))
                                .contentShape(RoundedRectangle(cornerRadius: 20))
                        }
                        .buttonStyle(.plain)
                        .accessibilitySelected(selected)
                    }

                    Divider().padding(.vertical, 10)
                    SectionHeading(title: "MORE")
                    Button { onOpenConnectors() } label: {
                        row(icon: "powerplug", title: "Connectors")
                    }
                    .buttonStyle(.plain)
                    Button { onOpenSkills() } label: {
                        row(icon: "sparkles", title: "Skills")
                    }
                    .buttonStyle(.plain)
                    Button { onOpenToolsets() } label: {
                        row(icon: "wrench.and.screwdriver", title: "Toolsets")
                    }
                    .buttonStyle(.plain)
                    Button { onOpenUsage() } label: {
                        row(icon: "chart.bar", title: "Usage")
                    }
                    .buttonStyle(.plain)

                    if !pinnedSessions.isEmpty {
                        Divider().padding(.vertical, 10)
                        SectionHeading(title: "PINNED")
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(pinnedSessions) { session in sessionButton(session) }
                        }
                        .animation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.32),
                                   value: pinnedSessions.map(\.id))
                    }

                    Divider().padding(.vertical, 10)
                    SectionHeading(title: "SIDE CHATS")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .trailing) { projectFilterMenu }
                    if sessions.isEmpty {
                        Text(emptyText)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if case .failed = chat.sessionsStatus {
                            Button("Retry loading chats") { chat.refreshSessions() }
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 14)
                                .padding(.bottom, 10)
                                .accessibilityIdentifier("sidebar.retryChats")
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                        ForEach(otherSessions) { session in sessionButton(session) }
                        }
                        // Only a row arriving, leaving or moving animates; a
                        // title or time changing in place does not.
                        .animation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.32),
                                   value: otherSessions.map(\.id))
                    }
                    if !historyHits.isEmpty {
                        Divider().padding(.vertical, 10)
                        SectionHeading(title: "FROM HISTORY")
                        ForEach(historyHits) { hit in historyButton(hit) }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8 + topInset)
            }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                footer
            }
        }
        .onAppear {
            chat.refreshSessions()
            bindOrganizer(load: isOpen)
        }
        .onChange(of: chat.sessionsStatus) { _, status in
            if status == .loaded { bindOrganizer(load: false) }
        }
        .task(id: SidebarSearchPresentation.normalized(query)) {
            let trimmed = SidebarSearchPresentation.normalized(query)
            guard trimmed.count >= SidebarOrganization.minimumServerQuery else {
                organizer.clearSearch()
                return
            }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            bindOrganizer(load: false)
            await organizer.search(trimmed, fallback: [])
        }
        .sheet(item: $moveTarget) { target in
            ProjectOrganizerSheet(sessionID: target.id, sessionTitle: target.title, store: organizer) { _ in
                chat.refreshSessions()
            }
        }
        .onChange(of: isOpen) { _, open in
            if open { bindOrganizer(load: true) }
            // A committed close ends the transient search session. The
            // panel remains mounted under the foreground, so onDisappear
            // cannot be used to release its keyboard or clear its filter.
            // A canceled dismissal leaves both untouched.
            if !open {
                searchFocused = false
                query = ""
            }
        }
        .alert("Rename chat", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renameTarget = nil }
            Button("Rename") {
                if let target = renameTarget, !renameText.isEmpty {
                    chat.renameSession(target.id, title: renameText)
                }
                renameTarget = nil
            }
        }
        .alert("Couldn't finish", isPresented: Binding(
            get: { chat.sessionNotice != nil },
            set: { if !$0 { chat.sessionNotice = nil } }
        )) {
            Button("OK", role: .cancel) { chat.sessionNotice = nil }
        } message: {
            Text(chat.sessionNotice ?? "")
        }
        .alert("Delete this chat?", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )) {
            Button("Cancel", role: .cancel) { deleteTarget = nil }
            Button("Delete", role: .destructive) {
                if let target = deleteTarget {
                    chat.deleteSession(target.id)
                }
                deleteTarget = nil
            }
        } message: {
            Text("This deletes the chat on the Mac for good.")
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            // Settings opens OVER the panel, so dismissing it lands
            // back on the open panel.
            GlassCircleButton(icon: "gearshape", label: "Settings") { showSettings = true }
            TextField("Search", text: $query)
                .focused($searchFocused)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .glass(in: Capsule())
            GlassCircleButton(icon: "square.and.pencil", label: "New chat") { onNewChat() }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 16)
    }

    // MARK: - Organization (pins, projects, history search, branches)

    @ViewBuilder
    private func sessionButton(_ session: HermesSessionRow) -> some View {
        Button {
            onSelectSession(session.id)
        } label: {
            let selected = isSelected(session)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title).lineLimit(1)
                    .fontWeight(Self.weight(running: chat.isRunning(session), unread: session.unread))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .selectedBackground(selected, in: RoundedRectangle(cornerRadius: 20))
            .opacity(chat.pendingSessions.contains(session.id) ? 0.45 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .disabled(chat.pendingSessions.contains(session.id))
        .accessibilitySelected(isSelected(session))
        .transition(reduceMotion ? .opacity
                    : .opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
        // Rename and delete were wired to alerts that
        // nothing could open; the menu reaches them.
        .contextMenu {
            Button(session.pinned ? "Unpin" : "Pin", systemImage: session.pinned ? "pin.slash" : "pin") {
                setPinned(session, !session.pinned)
            }
            Button("Move to Project", systemImage: "folder") {
                guarded(session.id, .move) { moveTarget = session }
            }
            if !organizer.branching.isUnsupported {
                Button("Branch", systemImage: "arrow.triangle.branch") { branch(session) }
            }
            Button("Rename", systemImage: "pencil") {
                renameText = session.title
                renameTarget = session
            }
            Button("Archive", systemImage: "archivebox") {
                guarded(session.id, .archive) { chat.archiveSession(session.id) }
            }
            Button("Delete", systemImage: "trash", role: .destructive) {
                guarded(session.id, .delete) { deleteTarget = session }
            }
        }
    }

    private func historyButton(_ hit: SessionSearchHit) -> some View {
        Button { onSelectSession(hit.id) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(hit.title).lineLimit(1)
                if let snippet = hit.snippet, !snippet.isEmpty {
                    Text(snippet).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens this chat from history")
    }

    @ViewBuilder
    private var projectFilterMenu: some View {
        let options = filterProjects
        if !options.isEmpty || projectFilter != nil {
            Menu {
                Button { projectFilter = nil } label: {
                    if projectFilter == nil { Label("All chats", systemImage: "checkmark") } else { Text("All chats") }
                }
                ForEach(options) { project in
                    Button { projectFilter = project.id } label: {
                        if projectFilter == project.id { Label(project.name, systemImage: "checkmark") } else { Text(project.name) }
                    }
                }
            } label: {
                Text(projectFilter.flatMap { id in organizer.projects.first { $0.id == id }?.name } ?? "All")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 32)
            }
            .accessibilityLabel("Project filter")
            .accessibilityValue(projectFilter.flatMap { id in organizer.projects.first { $0.id == id }?.name } ?? "All chats")
        }
    }

    private func bindOrganizer(load: Bool) {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-sidebarAppearanceFixture") { return }
        #endif
        let before = organizer.scope
        organizer.bind(scope: chat.organizationScope, transport: chat.organizationTransport())
        if organizer.scope != before { projectFilter = nil }
        guard load, organizer.scope != nil, organizer.projectsState != .loading else { return }
        Task { await organizer.loadProjects() }
    }

    /// Runs `action` only when the guard allows it; otherwise explains why
    /// through the panel's existing notice.
    private func guarded(_ key: String, _ action: SessionOrganizationAction, _ perform: () -> Void) {
        if let reason = SessionMutationGuard.blocker(for: action, facts: chat.organizationFacts(for: key)) {
            chat.sessionNotice = reason
            return
        }
        perform()
    }

    private func setPinned(_ session: HermesSessionRow, _ pinned: Bool) {
        bindOrganizer(load: false)
        Task {
            let outcome = await organizer.setPinned(session.id, pinned: pinned,
                                                    facts: chat.organizationFacts(for: session.id))
            switch outcome {
            case .done: chat.refreshSessions()
            case .absent, .stale: break
            case .blocked(let why), .refused(let why):
                chat.sessionNotice = (pinned ? "Could not pin this chat. " : "Could not unpin this chat. ") + why
                chat.refreshSessions()
            }
        }
    }

    private func branch(_ session: HermesSessionRow) {
        bindOrganizer(load: false)
        Task {
            switch await organizer.fork(session.id, facts: chat.organizationFacts(for: session.id)) {
            case .success(let id):
                chat.refreshSessions()
                onSelectSession(id)
            case .failure(.stale): break
            case .failure(let error): chat.sessionNotice = "Could not branch this chat. " + error.message
            }
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private static func relativeTime(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private func isSelected(_ session: HermesSessionRow) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-sidebarAppearanceFixture") { return session.id == "fixture-1" }
        #endif
        return tab == .chat && session.id == chat.currentKey
    }

    /// Quiet state in the title itself: regular when idle and read, semibold
    /// while running, bold when a reply is unread (unread wins).
    static func weight(running: Bool, unread: Bool) -> Font.Weight {
        unread ? .bold : running ? .semibold : .regular
    }

    private func row(icon: String, title: String, weight: Font.Weight? = nil) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .regular))
                .frame(width: 32)
            Text(title).font(.body.weight(weight ?? .regular))
            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

}
