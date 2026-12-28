import SwiftUI

/// The sub-agent card: a header that folds the rows, one row per
/// delegated child, a ring on a dotted rail. Running and waiting rows
/// are an empty ring (no spinner, as in the reference); the rest are
/// told apart by shape and colour so a failure never reads as done.
/// The host's own completion notice, shown where it belongs: in the
/// activity entry it completed, never as a chat bubble. The report is
/// the host's bounded text, kept behind a disclosure; the title is the
/// kind of work that finished, not a paraphrase of the output.
struct CompletionNotice: View {
    let kind: String?
    let report: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(kind == DelegationCompletion.processKind ? "Background process finished"
                 : kind == DelegationCompletion.displayKind ? "Background delegation finished"
                 : "Background work finished")
                .font(.footnote.weight(.semibold))
            DisclosureGroup("Report") {
                Text(report)
                    .font(.caption)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.footnote)
        }
        .padding(12)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct DelegationCard: View {
    let anchor: UUID
    @EnvironmentObject private var chat: HermesChat

    var body: some View {
        let tasks = chat.delegation.tasks(under: anchor)
        if !tasks.isEmpty { DelegationRows(tasks: tasks) }
    }
}

struct DelegationRows: View {
    let tasks: [DelegatedTask]
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    header
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint("Shows or hides the subagents")
            .accessibilityIdentifier("delegation.header")

            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tasks.enumerated()), id: \.element.id) { index, task in
                        DelegationRow(task: task, showConnector: index < tasks.count - 1)
                    }
                }
                .padding(.top, 8)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var header: some View {
        if tasks.contains(where: { $0.state.isLive }) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(DelegationLedger.header(tasks, now: context.date)).font(.caption.weight(.medium))
            }
        } else {
            Text(DelegationLedger.header(tasks)).font(.caption.weight(.medium))
        }
    }
}

private struct DelegationRow: View {
    let task: DelegatedTask
    let showConnector: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                DelegationIndicator(state: task.state)
                if showConnector {
                    DottedRail().frame(width: 1).frame(maxHeight: .infinity)
                }
            }
            .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.goal)
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(2)
                if let subtitle = DelegationLedger.subtitle(task) {
                    Text(subtitle)
                        .font(.caption2).foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.bottom, showConnector ? 8 : 0)
            Spacer(minLength: 0)
        }
        .padding(.leading, CGFloat(min(task.depth, 3)) * 14)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(task.goal)
        .accessibilityValue([DelegationLedger.word(task.state), DelegationLedger.subtitle(task)]
            .compactMap { $0 }.joined(separator: ". "))
    }
}

struct DelegationIndicator: View {
    let state: DelegatedTask.State
    static let done = Color(red: 16 / 255, green: 185 / 255, blue: 129 / 255)

    var body: some View {
        ZStack {
            switch state {
            case .queued, .running:
                Circle().stroke(Color.secondary.opacity(0.7), lineWidth: 1)
            case .completed:
                Circle().fill(Self.done)
                Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
            case .failed, .timedOut:
                Circle().fill(Color.red)
                Image(systemName: state == .timedOut ? "clock" : "xmark")
                    .font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
            case .interrupted:
                Circle().fill(Color.secondary)
                RoundedRectangle(cornerRadius: 1).fill(.white).frame(width: 5, height: 5)
            case .unknown:
                Circle().stroke(Color.secondary.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                Text("?").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
            }
        }
        .frame(width: 16, height: 16)
    }
}

private struct DottedRail: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                path.move(to: CGPoint(x: geo.size.width / 2, y: 0))
                path.addLine(to: CGPoint(x: geo.size.width / 2, y: geo.size.height))
            }
            .stroke(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
    }
}

/// The host's "background delegation finished" notice: one quiet line
/// with the full report behind a disclosure. When the sub-agent cards
/// already show this delegation the counts are left to them.
struct DelegationCompletionCard: View {
    let completion: DelegationCompletion
    @EnvironmentObject private var chat: HermesChat
    @State private var open = false

    var body: some View {
        let covered = chat.delegation.shows(delegation: completion.delegationID)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { open.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: completion.process == true ? "terminal" : "checkmark.circle")
                        .font(.system(size: 13, weight: .regular))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(completion.title).font(.footnote).lineLimit(2)
                        if !covered, let summary = completion.summary {
                            Text(summary).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    if !completion.report.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(completion.report.isEmpty)
            .accessibilityIdentifier("delegation.completion")
            .accessibilityValue(completion.report.isEmpty ? "" : (open ? "Report shown" : "Report hidden"))
            if open {
                Text(completion.report)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityIdentifier("delegation.report")
            }
        }
        // The row's own margin (the list gives every row 16 points) is the
        // bubbles' margin too; an extra inset here set this line off to one side.
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
