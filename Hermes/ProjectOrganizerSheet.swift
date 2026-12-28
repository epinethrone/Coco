import SwiftUI

/// Moves one conversation between declared projects, or creates a project
/// for it. Opened from the conversation's context menu in the sidebar.
struct ProjectOrganizerSheet: View {
    let sessionID: String
    let sessionTitle: String
    @ObservedObject var store: SessionOrganizationStore
    let onFinished: (String?) -> Void
    @EnvironmentObject private var chat: HermesChat
    @Environment(\.dismiss) private var dismiss
    @State private var newName = ""
    @State private var working = false
    @State private var problem: String?
    @FocusState private var nameFocused: Bool

    private var currentProject: String? { store.membership[sessionID] }
    private var assignable: [OrganizationProject] { store.projects.filter(\.assignable) }
    private var canCreate: Bool { !store.projectCreation.isUnsupported }

    var body: some View {
        CocoSettingsPage(title: "Move to project", onBack: { dismiss() }) {
            CocoSettingsGroup {
                CocoSettingsRow(icon: "bubble.left", title: sessionTitle,
                                subtitle: store.projectName(for: sessionID).map { "In \($0)" } ?? "Not in a project")
            }
            projectList
            createGroup
            if let problem { CocoSettingsNote(problem) }
            CocoSettingsNote("Moving changes only how the chat is grouped. Its messages, drafts and approvals stay with it.")
        }
        .disabled(working)
        .task { if store.projectsState == .idle { await store.loadProjects() } }
    }

    @ViewBuilder
    private var projectList: some View {
        switch store.projectsState {
        case .idle:
            CocoSettingsGroup { CocoSettingsRow(title: "Loading projects…") }
        case .loading where store.projects.isEmpty:
            CocoSettingsGroup { CocoSettingsRow(title: "Loading projects…") }
        case .failed(let reason) where store.projects.isEmpty:
            CocoSettingsGroup { CocoSettingsRow(title: "Projects could not be loaded", subtitle: reason) }
        default:
            CocoSettingsGroup(title: "Projects") {
                ForEach(assignable) { project in
                    choiceRow(title: project.name, subtitle: count(project),
                              selected: currentProject == project.id) {
                        Task { await move(.assign(project.id)) }
                    }
                    CocoSettingsDivider()
                }
                choiceRow(title: "No project", subtitle: "Keep it out of every project",
                          selected: currentProject == nil) {
                    Task { await move(.detach) }
                }
                CocoSettingsDivider()
                choiceRow(title: "Automatic", subtitle: "Group it by its working folder", selected: false) {
                    Task { await move(.automatic) }
                }
            }
            if case .offline(let reason) = store.projectsState { CocoSettingsNote(reason) }
        }
    }

    @ViewBuilder
    private var createGroup: some View {
        if canCreate {
            CocoSettingsGroup(title: "New project") {
                HStack(spacing: 12) {
                    TextField("Project name", text: $newName)
                        .focused($nameFocused)
                        .submitLabel(.done)
                        .onSubmit { Task { await create() } }
                        .accessibilityIdentifier("projects.newName")
                    Button("Create") { Task { await create() } }
                        .font(.body.weight(.semibold))
                        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityHint("Creates the project and moves this chat into it")
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 56)
            }
        } else if case .unsupported(let why) = store.projectCreation {
            CocoSettingsNote(why)
        }
    }

    private func count(_ project: OrganizationProject) -> String {
        project.sessionCount == 1 ? "1 chat" : "\(project.sessionCount) chats"
    }

    private func choiceRow(title: String, subtitle: String, selected: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body).foregroundStyle(Color.primary)
                    Text(subtitle).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark").font(.body.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func move(_ change: ProjectMembershipChange) async {
        working = true
        defer { working = false }
        problem = nil
        let outcome = await store.move(sessionID, to: change, facts: chat.organizationFacts(for: sessionID))
        switch outcome {
        case .done, .absent:
            onFinished(nil)
            dismiss()
        case .blocked(let why), .refused(let why):
            problem = "Could not move this chat. " + why
            await store.loadProjects()
        case .stale:
            dismiss()
        }
    }

    private func create() async {
        let name = newName
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        working = true
        problem = nil
        let result = await store.createProject(named: name)
        working = false
        switch result {
        case .success(let id):
            newName = ""
            await move(.assign(id))
        case .failure(let error):
            problem = error.message
        }
    }
}
