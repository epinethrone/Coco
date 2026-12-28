import SwiftUI

/// Native create/edit form for a host routine, shown inside the shared
/// profile detail sheet. Saving never arms a routine silently: activation
/// is a separate, explicitly confirmed action.
struct RoutineEditorView: View {
    enum Mode: Equatable {
        case create
        case edit(String)
    }

    let mode: Mode
    var onFinished: () -> Void

    @EnvironmentObject private var cronStore: CronJobsStore
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var presence: PresenceStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft = RoutineDraft()
    @State private var original = RoutineDraft()
    @State private var prepared = false
    @State private var targets: [RoutineDeliveryTarget]?
    @State private var targetsUnavailable = false
    @State private var openedScope: ProfileView.IdentityScope?
    @State private var note: String?
    @State private var confirmingActivation = false
    @State private var now = Date()

    private var currentScope: ProfileView.IdentityScope { .init(connection) }

    private var editedJob: ScheduledJob? {
        guard case .edit(let id) = mode, openedScope == nil || openedScope == currentScope else { return nil }
        return cronStore.visibleJobs(in: currentScope).first { $0.id == id }
    }

    private var zone: TimeZone { RoutineScheduleFormatter.timeZone(draft.timeZoneID) ?? .current }

    /// Host targets plus the routine's current destination when the host no
    /// longer lists it, so an untouched edit never changes delivery.
    private var offeredTargets: [RoutineDeliveryTarget] {
        var list = targets ?? [.local]
        if case .edit = mode, !list.contains(where: { $0.id == original.deliver }) {
            list.append(RoutineDeliveryTarget(id: original.deliver, name: "Current: \(original.deliver)", homeTargetSet: true))
        }
        return list
    }

    private var validation: Result<RoutineScheduleSpec, RoutineDraft.Problem> {
        draft.validate(targets: offeredTargets, now: now)
    }

    private var busy: Bool {
        switch mode {
        case .create: return cronStore.creating
        case .edit(let id): return cronStore.pendingJobs.contains(id)
        }
    }

    private var canWrite: Bool {
        guard let openedScope, currentScope.permitsWrite(loaded: cronStore.scope, opened: openedScope), !busy else { return false }
        if case .edit = mode {
            guard let editedJob, editedJob.permits(.edit).isAllowed else { return false }
        }
        return true
    }

    /// Editing a routine that is already active keeps it active; every other
    /// path starts paused unless activation is confirmed.
    private var editingActiveRoutine: Bool { editedJob?.enabled == true }

    var body: some View {
        ScrollView {
            if case .edit = mode, editedJob == nil {
                Text("This routine is no longer available in the opened profile.")
                    .foregroundStyle(.secondary)
                    .padding(22)
            } else if let refusal = editedJob.flatMap({ job -> String? in
                if case .refused(let reason) = job.permits(.edit) { return reason }
                return nil
            }) {
                Text(refusal)
                    .foregroundStyle(.secondary)
                    .padding(22)
            } else {
                form
            }
        }
        .navigationTitle(mode == .create ? "New routine" : "Edit routine")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: currentScope) { await prepare() }
        .onChange(of: currentScope) { _, _ in note = nil }
        .confirmationDialog("Activate this routine?", isPresented: $confirmingActivation, titleVisibility: .visible) {
            Button("Confirm & Activate") { Task { await save(.activate) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(activationSummary)
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 22) {
            CocoSettingsGroup(title: "Routine", fill: Color.surface) {
                TextField("Name", text: $draft.name)
                    .font(.body)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 52)
                    .accessibilityLabel("Routine name")
                CocoSettingsDivider(leading: 18)
                TextField("What should Hermes do?", text: $draft.prompt, axis: .vertical)
                    .font(.body)
                    .lineLimit(3...10)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .accessibilityLabel("Instructions")
                    .accessibilityHint("Hermes follows these instructions each time the routine runs.")
            }

            CocoSettingsGroup(title: "Schedule", fill: Color.surface) {
                Picker("Repeats", selection: $draft.schedule.kind) {
                    ForEach(RoutineSchedule.Kind.allCases) { kind in Text(kind.title).tag(kind) }
                }
                .pickerStyle(.menu)
                .padding(.horizontal, 18)
                .frame(minHeight: 52)
                CocoSettingsDivider(leading: 18)
                scheduleControls
                CocoSettingsDivider(leading: 18)
                NavigationLink {
                    RoutineTimeZonePicker(selection: $draft.timeZoneID)
                } label: {
                    HStack {
                        Text("Time zone").foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Text(draft.timeZoneID.replacingOccurrences(of: "_", with: " "))
                            .foregroundStyle(CocoSettingsStyle.secondary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(CocoSettingsStyle.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 18)
                    .frame(minHeight: 52)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Time zone, \(draft.timeZoneID)")
            }

            preview

            CocoSettingsGroup(title: "Delivery", fill: Color.surface) {
                if targets == nil && !targetsUnavailable {
                    HStack { Text("Loading destinations…").foregroundStyle(.secondary); Spacer() }
                        .padding(.horizontal, 18).frame(minHeight: 52)
                } else {
                    Picker("Send results to", selection: $draft.deliver) {
                        ForEach(offeredTargets) { target in Text(target.label).tag(target.id) }
                    }
                    .pickerStyle(.menu)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 52)
                }
                if targetsUnavailable {
                    explanation("Hermes didn't list its delivery channels, so only saving locally is offered.")
                }
                if let warning = offeredTargets.first(where: { $0.id == draft.deliver })?.warning {
                    explanation(warning)
                }
                if draft.deliver == "local" {
                    explanation("Results are saved on the Mac. Hermes will not message you.")
                }
            }

            actions
        }
        .padding(.horizontal, 22)
        .padding(.top, 12)
        .padding(.bottom, 26)
    }

    @ViewBuilder private var scheduleControls: some View {
        switch draft.schedule.kind {
        case .once:
            DatePicker("Runs at", selection: onceBinding, in: now..., displayedComponents: [.date, .hourAndMinute])
                .environment(\.timeZone, zone)
                .padding(.horizontal, 18).frame(minHeight: 52)
        case .interval:
            Stepper(value: intervalValue, in: 1...(intervalInHours ? 24 * 365 : 59)) {
                Text(RoutineScheduleFormatter.intervalLabel(minutes: draft.schedule.intervalMinutes))
            }
            .padding(.horizontal, 18).frame(minHeight: 52)
            CocoSettingsDivider(leading: 18)
            Picker("Unit", selection: intervalUnit) {
                Text("Minutes").tag(false)
                Text("Hours").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 18).padding(.vertical, 10)
        case .daily, .weekdays, .weekly, .monthly:
            if draft.schedule.kind == .weekly {
                Picker("Day", selection: $draft.schedule.weekday) {
                    ForEach(0..<7, id: \.self) { Text(RoutineScheduleFormatter.weekdayNames[$0]).tag($0) }
                }
                .pickerStyle(.menu)
                .padding(.horizontal, 18).frame(minHeight: 52)
                CocoSettingsDivider(leading: 18)
            }
            if draft.schedule.kind == .monthly {
                Stepper(value: $draft.schedule.dayOfMonth, in: 1...31) {
                    Text("On the \(RoutineScheduleFormatter.ordinal(draft.schedule.dayOfMonth))")
                }
                .padding(.horizontal, 18).frame(minHeight: 52)
                CocoSettingsDivider(leading: 18)
            }
            DatePicker("Time", selection: timeBinding, displayedComponents: .hourAndMinute)
                .environment(\.timeZone, zone)
                .padding(.horizontal, 18).frame(minHeight: 52)
        case .custom:
            TextField("Minute Hour Day Month Weekday", text: $draft.schedule.cronExpression)
                .font(.body.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 18).frame(minHeight: 52)
                .accessibilityLabel("Cron expression")
                .accessibilityHint("Five fields: minute, hour, day of month, month and weekday.")
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch RoutineScheduleFormatter.validate(draft.schedule, timeZoneID: draft.timeZoneID, now: now) {
            case .success(let spec):
                Text(spec.summary)
                    .font(.body.weight(.semibold))
                Text(spec.previewIsApproximate ? "Counted from when Hermes saves it. Upcoming:" : "Next runs (\(spec.timeZoneID.replacingOccurrences(of: "_", with: " "))):")
                    .font(.subheadline)
                    .foregroundStyle(CocoSettingsStyle.secondary)
                ForEach(spec.nextRuns, id: \.self) { date in
                    Text(RoutineScheduleFormatter.previewLabel(date, in: zone))
                        .font(.subheadline)
                }
                ForEach(Array(spec.notes.enumerated()), id: \.offset) { _, dstNote in
                    Label(dstNote.message, systemImage: "clock.arrow.circlepath")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            case .failure(let error):
                Label(error.message, systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        VStack(spacing: 10) {
            if case .failure(let problem) = validation {
                Text(problem.message)
                    .font(.footnote)
                    .foregroundStyle(CocoSettingsStyle.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if editingActiveRoutine {
                primaryButton("Save Changes") { Task { await save(.activate) } }
                secondaryButton("Save and Pause") { Task { await save(.keepPaused) } }
            } else {
                primaryButton("Confirm & Activate") { confirmingActivation = true }
                    .accessibilityHint("Asks for confirmation before the routine starts running.")
                secondaryButton(mode == .create ? "Save Paused Draft" : "Save, Keep Paused") { Task { await save(.keepPaused) } }
                    .accessibilityHint("Saves without scheduling any runs.")
            }
            if busy {
                ProgressView().accessibilityLabel("Saving")
            }
            if let note {
                Text(note)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button { haptic(); action() } label: {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
                .background(Color.blue, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canWrite || !isValid)
        .opacity(canWrite && isValid ? 1 : 0.5)
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button { haptic(); action() } label: {
            Text(title)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
                .background(Color.surface, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!canWrite || !isValid)
        .opacity(canWrite && isValid ? 1 : 0.5)
    }

    private func explanation(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(CocoSettingsStyle.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.bottom, 12)
    }

    private var isValid: Bool {
        if case .success = validation { return true }
        return false
    }

    private var activationSummary: String {
        guard case .success(let spec) = validation else { return "" }
        let target = offeredTargets.first { $0.id == draft.deliver }?.label ?? draft.deliver
        let next = spec.nextRuns.first.map { RoutineScheduleFormatter.previewLabel($0, in: zone) } ?? "not scheduled"
        return "\(spec.summary). First run: \(next). Results: \(target)."
    }

    // MARK: Bindings

    private var onceBinding: Binding<Date> {
        Binding(
            get: { RoutineWallClockResolution.resolve(draft.schedule.once, in: zone).firstInstant ?? now.addingTimeInterval(3600) },
            set: { draft.schedule.once = RoutineWallClock($0, in: zone) })
    }

    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                var wall = RoutineWallClock(now, in: zone)
                wall.hour = draft.schedule.hour
                wall.minute = draft.schedule.minute
                return RoutineWallClockResolution.resolve(wall, in: zone).firstInstant ?? now
            },
            set: {
                let wall = RoutineWallClock($0, in: zone)
                draft.schedule.hour = wall.hour
                draft.schedule.minute = wall.minute
            })
    }

    private var intervalInHours: Bool { draft.schedule.intervalMinutes % 60 == 0 }

    private var intervalValue: Binding<Int> {
        Binding(
            get: { intervalInHours ? draft.schedule.intervalMinutes / 60 : draft.schedule.intervalMinutes },
            set: { draft.schedule.intervalMinutes = intervalInHours ? $0 * 60 : $0 })
    }

    private var intervalUnit: Binding<Bool> {
        Binding(
            get: { intervalInHours },
            set: { hours in
                let current = draft.schedule.intervalMinutes
                if hours, current % 60 != 0 { draft.schedule.intervalMinutes = max(1, current) * 60 }
                if !hours, current % 60 == 0 { draft.schedule.intervalMinutes = max(1, min(59, current / 60)) }
            })
    }

    // MARK: Loading and saving

    private func prepare() async {
        if openedScope == nil { openedScope = currentScope }
        guard openedScope == currentScope else { return }
        now = Date()
        if !prepared {
            if case .edit = mode, let record = editedJob?.record {
                draft = RoutineDraft.from(record, now: now)
            } else {
                draft = RoutineDraft()
                draft.schedule.once = RoutineWallClock(now.addingTimeInterval(3600), in: zone)
            }
            original = draft
            prepared = true
        }
        guard let openedScope else { return }
        let loaded = await cronStore.deliveryTargets(expected: openedScope)
        guard !Task.isCancelled, openedScope == currentScope else { return }
        targets = loaded
        targetsUnavailable = loaded == nil
    }

    private func save(_ activation: RoutineActivation) async {
        guard canWrite, let openedScope else { return }
        now = Date()
        guard case .success(let spec) = validation else { return }
        let outcome: RoutineWriteOutcome
        switch mode {
        case .create:
            outcome = await cronStore.create(draft, spec: spec, activation: activation, expected: openedScope)
        case .edit:
            guard let job = editedJob else { return }
            outcome = await cronStore.update(job, original: original, draft: draft, spec: spec,
                                             activation: activation, expected: openedScope)
        }
        switch outcome {
        case .saved(_, let active):
            presence.log(.schedule, title: draft.name, summary: mode == .create
                         ? (active ? "Created and activated from iPhone" : "Saved as a paused draft from iPhone")
                         : (active ? "Edited from iPhone" : "Edited and paused from iPhone"), outcome: "Done")
            // An edit returns to the routine; a new routine closes the sheet.
            if case .edit = mode { dismiss() }
            onFinished()
        case .savedWithWarning(_, _, let message):
            original = draft
            note = message
        case .rejected(let message), .conflict(let message), .refused(let message):
            note = message
        case .duplicate:
            note = "A save for this routine is already in progress."
        case .stale:
            note = "The profile changed before Hermes answered. Nothing was changed here."
        case .transportFailed:
            note = "Hermes didn't answer. Check the routine list before trying again."
        }
    }
}

/// Searchable IANA time zone list.
struct RoutineTimeZonePicker: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var zones: [String] {
        let all = TimeZone.knownTimeZoneIdentifiers
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return all }
        return all.filter {
            $0.localizedCaseInsensitiveContains(trimmed)
                || $0.replacingOccurrences(of: "_", with: " ").localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        List(zones, id: \.self) { zone in
            Button {
                haptic()
                selection = zone
                dismiss()
            } label: {
                HStack {
                    Text(zone.replacingOccurrences(of: "_", with: " ")).foregroundStyle(.primary)
                    Spacer()
                    if zone == selection {
                        Image(systemName: "checkmark").foregroundStyle(.blue).accessibilityHidden(true)
                    }
                }
            }
            .accessibilityAddTraits(zone == selection ? [.isSelected] : [])
        }
        .searchable(text: $query, prompt: "Search time zones")
        .navigationTitle("Time zone")
        .navigationBarTitleDisplayMode(.inline)
    }
}
