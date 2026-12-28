import SwiftUI

// MARK: - Step detail (one step's full record)

/// A read-only view of the selected MAIN row, as the reference design shows it: the step
/// title, a plain explanation, bullets of what the result showed and the
/// files the step delivered. A raw command line, where it ran, duration
/// and exit code sit behind one quiet technical disclosure, never as the
/// content (C11).
struct StepDetailView: View {
    let activityID: UUID
    let stepID: UUID
    @EnvironmentObject private var presence: PresenceStore
    @Environment(\.dismiss) private var back

    var body: some View {
        ScrollView {
            if let activity = presence.activity(activityID),
               let step = activity.steps.first(where: { $0.id == stepID }) {
                let detail = activity.work?.stepDetail(stepID) ?? Self.savedDetail(step)
                let call = activity.work?.calls.first(where: { $0.row == stepID })
                let running = activity.work?.phase.open == true && call?.result == nil && call?.started == true
                let files = activity.presentation.deliverables.filter { $0.stepID == stepID }.map(\.name)
                StepDetailContent(title: step.headline ?? step.title,
                                  action: detail.explanation.isEmpty ? Self.displayAction(detail, call: call, running: running) : detail.explanation,
                                  bullets: Self.visibleBullets(detail),
                                  files: files,
                                  technical: Self.technicalEntries(detail, call: call, step: step))
                    .padding(.leading, 20)
                    .padding(.trailing, 24)
                    .padding(.top, 8)
                    .padding(.bottom, 26)
            } else {
                Text("This step is no longer available.")
                    .foregroundStyle(.secondary)
                    .padding(20)
            }
        }
        .background { ProfileView.cardBackground.ignoresSafeArea() }
        .navigationBarBackButtonHidden()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { back() } label: {
                    Image(systemName: "arrow.left")
                        .font(.system(size: 20, weight: .medium))
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    /// Inline code (`like this`) renders as code; nothing else in step
    /// copy is interpreted as Markdown. Kept for existing callers; the view
    /// styles code through `ActivityStyle.inlineCode`.
    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// What the step found; when the record shows no finding, only the plain
    /// confirmation lines. Exit codes, durations and output counts stay in
    /// the disclosure.
    static func visibleBullets(_ detail: StepDetail) -> [String] {
        if !detail.findings.isEmpty { return detail.findings }
        return detail.explanation.isEmpty ? detail.bullets : detail.bullets.filter(CocoCopy.isPlainFinding)
    }

    /// The explanation line. A shell command is not prose: when the recorded
    /// action would lead with the raw command line, the explanation says what
    /// the step did in words and the command moves to the disclosure.
    static func displayAction(_ detail: StepDetail, call: ActivityWork.Call?, running: Bool) -> String {
        guard let call, call.operationKind == .command,
              let raw = call.invocation?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              detail.action.contains(raw) else { return detail.action }
        func sentence(_ text: String) -> String { text.hasSuffix(".") ? text : text + "." }
        func plain(_ text: String) -> String {
            text.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        }
        if !running, let enriched = call.enriched?.trimmingCharacters(in: .whitespacesAndNewlines),
           !enriched.isEmpty, !enriched.contains(raw) {
            return sentence(enriched)
        }
        if !running, let grounded = ActivityWork.groundedDescription(call), !grounded.contains(raw),
           plain(grounded) != plain(call.title) {
            return grounded
        }
        let place = call.location.map { " in `\($0)`" } ?? ""
        if running { return "Running a command\(place)." }
        return call.result?.verdict == .succeeded ? "Ran a command\(place)." : "Tried to run a command\(place)."
    }

    /// The facts behind the quiet disclosure: the operation's own argument,
    /// where it ran, and duration / exit code.
    static func technicalEntries(_ detail: StepDetail, call: ActivityWork.Call?,
                                 step: ProfileStep) -> [ActivityTechnicalDisclosure.Entry] {
        var entries: [ActivityTechnicalDisclosure.Entry] = []
        if let raw = call?.invocation?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let label: String = switch call?.operationKind {
            case .command: "Command"
            case .reading, .editing: "Path"
            case .search: "Pattern"
            case .lookup: "Query"
            default: "Input"
            }
            entries.append(.init(label: label, value: raw))
        } else if let command = step.command?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty {
            entries.append(.init(label: "Command", value: command))
        }
        if let location = call?.location, !location.isEmpty {
            entries.append(.init(label: call?.operationKind == .search ? "Searched in" : "Ran in", value: location))
        }
        if let metadata = detail.metadata, !metadata.isEmpty {
            entries.append(.init(label: "Result", value: metadata, monospaced: false))
        }
        return entries
    }

    /// A step saved without a work record (older narrated history).
    static func savedDetail(_ step: ProfileStep) -> StepDetail {
        let action: String
        switch step.state {
        case .done: action = "This step completed."
        case .current: action = "This step is still in progress."
        case .pending: action = "No outcome was confirmed for this step."
        case .failed: action = "This step failed."
        }
        if let detail = ActivityDetail.timelineDetail(step) {
            return StepDetail(action: action, bullets: [detail], metadata: nil)
        }
        return StepDetail(action: action, bullets: [], metadata: nil)
    }
}

// BEGIN PORTABLE: step-detail-content
/// The step page body: title, explanation, bullets with inline code, the
/// delivered files and the quiet technical disclosure. Measured against the
/// The reference design step-detail screenshots.
struct StepDetailContent: View {
    let title: String
    let action: String
    let bullets: [String]
    var files: [String] = []
    var technical: [ActivityTechnicalDisclosure.Entry] = []
    /// The render harness opens the disclosure; the app starts collapsed.
    var technicalOpen = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    /// Centres the 3.7 pt dot on the first 21.7 pt bullet line; scales with
    /// the text.
    @ScaledMetric(relativeTo: .subheadline) private var dotTop: CGFloat = 9

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(ActivityStyle.Fonts.detailTitle)
                .foregroundStyle(.primary)
                .lineHeight(.multiple(factor: ActivityStyle.stepPageTitlePitch))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(code(action))
                .font(ActivityStyle.Fonts.detailCopy)
                .foregroundStyle(.primary)
                .lineHeight(.multiple(factor: ActivityStyle.copyPitch))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, ActivityMetrics.stepTitleToProse)
                .accessibilityIdentifier("activity.step.action")
            if !bullets.isEmpty {
                VStack(alignment: .leading, spacing: ActivityMetrics.bulletGap) {
                    ForEach(Array(bullets.enumerated()), id: \.offset) { index, point in
                        bullet(code(point))
                            .accessibilityIdentifier("activity.step.result.\(index)")
                    }
                }
                .padding(.top, ActivityMetrics.proseToBullets)
            }
            if !files.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(files.enumerated()), id: \.offset) { index, name in
                        Label {
                            Text(name)
                                .font(ActivityStyle.Fonts.copyCode)
                                .foregroundStyle(ActivityStyle.inlineCode)
                                .textSelection(.enabled)
                        } icon: {
                            Image(systemName: "doc.text")
                                .foregroundStyle(ActivityStyle.secondary)
                        }
                        .font(ActivityStyle.Fonts.detailCopy)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("Delivered file \(name)")
                        .accessibilityIdentifier("activity.step.file.\(index)")
                    }
                }
                .padding(.top, ActivityMetrics.proseToBullets)
            }
            if !technical.isEmpty {
                ActivityTechnicalDisclosure(entries: technical, open: technicalOpen)
                    .padding(.top, 22)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func code(_ text: String) -> AttributedString {
        ActivityStyle.inlineCode(text, scheme: scheme, increased: contrast == .increased)
    }

    private func bullet(_ text: AttributedString) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Circle()
                .fill(.primary)
                .frame(width: 3.7, height: 3.7)
                .padding(.leading, 9.7)
                .padding(.top, dotTop)
                .accessibilityHidden(true)
            Text(text)
                .font(ActivityStyle.Fonts.detailCopy)
                .foregroundStyle(.primary)
                .lineHeight(.multiple(factor: ActivityStyle.bulletPitch))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 8.6)
        }
    }
}
// END PORTABLE: step-detail-content


/// The SOUL / MEMORY editor sheet. SOUL saves back to the
/// host; MEMORY is read-only here: Hermes offers no write
/// route for it, so the sheet says so.
struct IdentityEditor: View {
    let kind: ProfileView.IdentityKind
    var onSaved: () -> Void
    @EnvironmentObject private var identityStore: ProfileView.IdentityStore
    @EnvironmentObject private var connection: HermesConnection
    @State private var draft = ""
    @State private var saveFailed = false
    @State private var openedScope: ProfileView.IdentityScope?
    @State private var seeded = false
    @State private var saving = false

    private var currentScope: ProfileView.IdentityScope { .init(connection) }
    private var sameScope: Bool {
        openedScope == currentScope && identityStore.scope == currentScope
    }
    private var canSave: Bool {
        currentScope.permitsWrite(loaded: identityStore.scope, opened: openedScope)
            && seeded && identityStore.soulSnapshot != nil
    }

    private func seedDraft() {
        guard kind == .soul, !seeded, sameScope,
              let snapshot = identityStore.soulSnapshot else { return }
        draft = snapshot.text
        seeded = true
    }

    var body: some View {
        Group {
            if kind == .soul {
                VStack(alignment: .leading, spacing: 8) {
                    if sameScope && seeded {
                        TextEditor(text: $draft)
                            .disabled(saving)
                            .font(.system(.callout, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .padding(12)
                            .accessibilityIdentifier("profile.soul.editor")
                    } else {
                        ContentUnavailableView(
                            sameScope && identityStore.loading ? "Loading Soul…" : "Soul unavailable",
                            systemImage: "doc.badge.ellipsis",
                            description: Text("Wait for a confirmed read of this profile before editing. If the profile changed, reopen this editor."))
                    }
                }
                    .font(.system(.callout, design: .monospaced))
                    .safeAreaInset(edge: .bottom) {
                        Button {
                            guard !saving, canSave, let openedScope else { return }
                            let text = draft
                            saving = true
                            Task {
                                defer { saving = false }
                                if await identityStore.saveSoul(text, expected: openedScope) {
                                    onSaved()
                                } else {
                                    saveFailed = true
                                }
                            }
                        } label: {
                            HStack {
                                if saving { ProgressView().tint(.white) }
                                Text(saving ? "Saving…" : "Save")
                                    .font(.body.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 50)
                            .foregroundStyle(.white)
                            .background(Color.blue, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(saving || !canSave)
                        .opacity(canSave ? 1 : 0.5)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 8)
                        .background(ProfileView.cardBackground)
                    }
            } else if sameScope, let text = identityStore.memoryText {
                ScrollView {
                    if identityStore.memoryTruncated {
                        Text("Showing a limited preview of MEMORY.md.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 20)
                    }
                    Text(text)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
            } else {
                Text("Hermes' memory could not be read here.")
                    .foregroundStyle(.secondary)
                    .padding(20)
            }
        }
        .background(ProfileView.cardBackground)
        .alert("That did not save.", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        }
        .onAppear {
            if openedScope == nil { openedScope = currentScope }
            seedDraft()
        }
        .onChange(of: identityStore.soulSnapshot) { _, _ in seedDraft() }
        .onChange(of: identityStore.scope) { _, _ in seedDraft() }
    }
}
