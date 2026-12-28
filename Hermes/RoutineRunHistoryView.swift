import SwiftUI

/// Verified run history for one routine: last and next run, live state,
/// failure streak and the host's reconciled execution rows. Empty or
/// unavailable history is stated as such, never as "never ran".
struct RoutineRunHistoryView: View {
    let jobID: String

    enum LoadState: Equatable {
        case loading
        case loaded(RoutineRunHistory)
        case unavailable
    }

    @EnvironmentObject private var cronStore: CronJobsStore
    @EnvironmentObject private var connection: HermesConnection
    @State private var state: LoadState = .loading
    @State private var openedScope: ProfileView.IdentityScope?

    private var currentScope: ProfileView.IdentityScope { .init(connection) }

    private var job: ScheduledJob? {
        guard openedScope == nil || openedScope == currentScope else { return nil }
        return cronStore.visibleJobs(in: currentScope).first { $0.id == jobID }
    }

    var body: some View {
        ScrollView {
            if let job {
                VStack(alignment: .leading, spacing: 22) {
                    summary(job)
                    history(job)
                }
                .padding(.horizontal, 22)
                .padding(.top, 12)
                .padding(.bottom, 26)
            } else {
                Text("This routine is no longer available in the opened profile.")
                    .foregroundStyle(.secondary)
                    .padding(22)
            }
        }
        .navigationTitle("Run history")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: currentScope) {
            if openedScope == nil { openedScope = currentScope }
            await load()
        }
    }

    private func summary(_ job: ScheduledJob) -> some View {
        let record = job.record
        let zone = record?.timeZoneID.flatMap(RoutineScheduleFormatter.timeZone) ?? .current
        return CocoSettingsGroup(title: "Status", fill: Color.surface) {
            fact("Last run", value: record?.lastRunAt.map { RoutineScheduleFormatter.previewLabel($0, in: zone) } ?? "No run recorded",
                 detail: record?.lastStatus.flatMap(RoutineRunStatus.from)?.label)
            CocoSettingsDivider(leading: 18)
            fact("Next run", value: nextRunText(job, record: record, zone: zone), detail: nil)
            if let live = record?.liveExecutionStatus, RoutineRunStatus.from(live) == .running {
                CocoSettingsDivider(leading: 18)
                fact("Now", value: "Running", detail: "Hermes has claimed this run. The outcome appears below when it finishes.")
            }
            if let record, record.failureStreak > 0 {
                CocoSettingsDivider(leading: 18)
                fact("Failures", value: record.failureStreak == 1 ? "Last run failed" : "\(record.failureStreak) failures in a row",
                     detail: record.lastError.map { String($0.prefix(240)) })
            }
            if let record {
                CocoSettingsDivider(leading: 18)
                fact("Delivery", value: record.deliver == "local" ? "Save only, no message" : record.deliver.capitalized, detail: nil)
            }
        }
    }

    private func nextRunText(_ job: ScheduledJob, record: RoutineRecord?, zone: TimeZone) -> String {
        if record?.isTerminal == true { return "Finished, nothing scheduled" }
        if !job.enabled { return "Paused" }
        guard let next = record?.nextRunAt ?? job.nextRunAt else { return "Not scheduled" }
        return RoutineScheduleFormatter.previewLabel(next, in: zone)
    }

    @ViewBuilder private func history(_ job: ScheduledJob) -> some View {
        switch state {
        case .loading:
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading runs…").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .unavailable:
            Text("Run history could not be loaded.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        case .loaded(let history):
            if history.runs.isEmpty {
                Text(job.record?.lastRunAt != nil
                     ? "Hermes recorded a run, but its history is not available."
                     : "No runs are recorded for this routine yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                CocoSettingsGroup(title: "Runs", fill: Color.surface) {
                    ForEach(Array(history.runs.enumerated()), id: \.element.id) { index, run in
                        NavigationLink {
                            RoutineRunDetailView(run: run, zone: job.record?.timeZoneID.flatMap(RoutineScheduleFormatter.timeZone) ?? .current)
                        } label: {
                            RoutineRunRow(run: run)
                        }
                        .buttonStyle(.plain)
                        if index < history.runs.count - 1 { CocoSettingsDivider(leading: 18) }
                    }
                }
                if history.partial {
                    Text("Older runs were pruned. Only the latest outcome is recorded.")
                        .font(.footnote)
                        .foregroundStyle(CocoSettingsStyle.secondary)
                }
            }
        }
    }

    private func fact(_ title: String, value: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.body)
                Spacer(minLength: 8)
                Text(value)
                    .foregroundStyle(CocoSettingsStyle.secondary)
                    .multilineTextAlignment(.trailing)
            }
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(CocoSettingsStyle.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(minHeight: 52)
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        guard let openedScope, openedScope == currentScope, let job else {
            state = .unavailable
            return
        }
        if case .loaded = state {} else { state = .loading }
        let history = await cronStore.runHistory(job, expected: openedScope)
        guard !Task.isCancelled, openedScope == currentScope else { return }
        state = history.map(LoadState.loaded) ?? .unavailable
    }
}

struct RoutineRunRow: View {
    let run: RoutineRun

    static func whenText(_ run: RoutineRun) -> String {
        guard let date = run.startedAt ?? run.endedAt else { return "Time not recorded" }
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEE d MMM HH:mm")
        return formatter.string(from: date)
    }

    var tint: Color {
        switch run.status {
        case .completed: return .green
        case .running: return .blue
        case .failed, .deliveryFailed, .missed: return .red
        case .cancelled: return .orange
        case .unconfirmed: return .secondary
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(tint).frame(width: 8, height: 8).padding(.top, 7).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.whenText(run)).font(.body)
                Text([run.status.label, run.delivery?.label].compactMap { $0 }.joined(separator: ", "))
                    .font(.subheadline)
                    .foregroundStyle(CocoSettingsStyle.secondary)
                if let line = run.reason ?? run.summary {
                    Text(line)
                        .font(.footnote)
                        .foregroundStyle(CocoSettingsStyle.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(CocoSettingsStyle.secondary)
                .padding(.top, 4)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct RoutineRunDetailView: View {
    let run: RoutineRun
    let zone: TimeZone

    private var sourceText: String {
        switch run.source {
        case .agentSession: return "Assistant run"
        case .scriptOutput: return "Script run"
        case .ledgerOnly: return "Recorded by the scheduler; no output was kept"
        case .latestSummary: return "Latest outcome only; earlier history was pruned"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                CocoSettingsGroup(title: "Run", fill: Color.surface) {
                    row("Status", run.status.label)
                    CocoSettingsDivider(leading: 18)
                    row("Started", run.startedAt.map { RoutineScheduleFormatter.previewLabel($0, in: zone) } ?? "Not recorded")
                    if let ended = run.endedAt, ended != run.startedAt {
                        CocoSettingsDivider(leading: 18)
                        row("Ended", RoutineScheduleFormatter.previewLabel(ended, in: zone))
                    }
                    CocoSettingsDivider(leading: 18)
                    row("Delivery", run.delivery?.label ?? "Not reported")
                    CocoSettingsDivider(leading: 18)
                    row("Record", sourceText)
                }
                if let reason = run.reason {
                    CocoSettingsGroup(title: run.status == .cancelled ? "Reason" : "Failure", fill: Color.surface) {
                        Text(reason).padding(18).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let summary = run.summary {
                    CocoSettingsGroup(title: "Output preview", fill: Color.surface) {
                        Text(summary).padding(18).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("Hermes shares a short preview. The full output stays on the Mac.")
                        .font(.footnote)
                        .foregroundStyle(CocoSettingsStyle.secondary)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 12)
            .padding(.bottom, 26)
        }
        .navigationTitle("Run")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer(minLength: 8)
            Text(value).foregroundStyle(CocoSettingsStyle.secondary).multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(minHeight: 52)
        .accessibilityElement(children: .combine)
    }
}
