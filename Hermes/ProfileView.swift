import SwiftUI

// MARK: - Profile view

/// What a tapped row opens. Ids, not snapshots: the sheet reads
/// the live record and keeps updating while work runs.
enum ProfileDetail: Identifiable, Equatable {
    case activity(UUID)
    case request(UUID)
    case history(UUID)
    case job(String)
    case newRoutine
    case identity(ProfileView.IdentityKind)

    var id: String {
        switch self {
        case .activity(let id): return "activity-\(id)"
        case .request(let id): return "request-\(id)"
        case .history(let id): return "history-\(id)"
        case .job(let id): return "job-\(id)"
        case .newRoutine: return "routine-new"
        case .identity(let kind): return "identity-\(kind.rawValue)"
        }
    }
}

/// A fresh presentation identity even when the same row is reopened.
/// Delayed callbacks from an earlier sheet cannot dismiss its replacement.
private struct ProfileDetailPresentation: Identifiable {
    let id = UUID()
    let route: ProfileDetail
}

struct ProfileView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Detail-sheet surface, distinct from the shared profile canvas.
    /// The profile tabs all use the accepted Activity page appearance.
    static var cardBackground: Color { .profileCard }

    var topInset: CGFloat = 0
    var close: () -> Void
    /// Hands a prompt to the chat composer and closes the profile.
    var onDiscuss: (String) -> Void = { _ in }
    var onOpenApprovalChat: () -> Void = {}

    @Environment(\.themeColor) private var themeColor
    @State private var tab: ProfileTab = .activity
    /// Every profile detail uses the accepted Activity card presentation.
    @State private var detail: ProfileDetailPresentation? = nil
    @EnvironmentObject private var presence: PresenceStore
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var chat: HermesChat
    @StateObject private var cronStore = CronJobsStore()
    @StateObject private var identityStore = IdentityStore()
    private var identityScope: IdentityScope { IdentityScope(connection) }

    init(topInset: CGFloat = 0, close: @escaping () -> Void,
         onDiscuss: @escaping (String) -> Void = { _ in }, onOpenApprovalChat: @escaping () -> Void = {}) {
        self.topInset = topInset
        self.close = close
        self.onDiscuss = onDiscuss
        self.onOpenApprovalChat = onOpenApprovalChat
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    header(topInset: topInset)
                    tabBar
                    ScrollView {
                        page
                            .padding(.horizontal, 16)
                            .padding(.top, 20)
                            .padding(.bottom, 30)
                    }
                    .softVerticalScrollEdge()
                }
            }
        }
        // The header's position comes from the passed inset
        // alone. Without this, a container that brings its own
        // safe area (the profile's cover, say) adds the
        // screen's inset a second time and the header sinks.
        .ignoresSafeArea(edges: .top)
        .background(Color.activityPage)
        .environmentObject(cronStore)
        .environmentObject(identityStore)
        .onAppear {
            // Open straight on what needs him, when something does.
            if !presence.openRequests.isEmpty || !chat.parkedApprovals.isEmpty { tab = .permissions }
        }
        .task(id: identityScope) {
            await cronStore.load(connection: connection)
        }
        .task(id: identityScope) {
            await identityStore.load(connection: connection)
        }
        // One native presentation and navigation stack for all detail
        // routes. The accepted Activity geometry is the sole source of truth.
        .sheet(item: $detail) { presentation in
            NavigationStack {
                detailContent(presentation)
                    .navigationDestination(for: StepRoute.self) { route in
                        StepDetailView(activityID: route.activity, stepID: route.step)
                    }
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            detailBadge(presentation.route)
                                .fixedSize()
                                .padding(.leading, 4)
                        }
                        .sharedBackgroundVisibility(.hidden)
                        ToolbarItem(placement: .topBarTrailing) {
                            CloseCircleButton(font: .system(size: 17, weight: .medium)) { closeDetail(presentation) }
                                .accessibilityIdentifier("profile.detail.close")
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
            }
            // The presented hierarchy must receive the same live stores as
            // the profile page; inner modifiers on the presenting view do
            // not reliably propagate into this separate presentation.
            .environmentObject(cronStore)
            .environmentObject(identityStore)
            .environmentObject(presence)
            .environmentObject(connection)
            .environmentObject(chat)
            .presentationDetents([.large])
            .presentationDragIndicator(.hidden)
            .presentationCornerRadius(36)
            .presentationBackground(Self.cardBackground)
        }
    }


    // MARK: Header and tab bar

    private func header(topInset: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack {
                CloseCircleButton { close() }
                    .accessibilityIdentifier("profile.header.close")
                Spacer()
                Button { haptic() } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .glass(in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share")
                .accessibilityIdentifier("profile.header.share")
            }
            .padding(.horizontal, 16)
            .padding(.top, topInset + 4)

            // The portrait, bigger here than in the header, with
            // the little pencil badge from the original.
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Circle().fill(themeColor)
                    AvatarVideo(resource: profileVideoResource)
                        .id(profileVideoResource)
                        .transition(.opacity)
                }
                .frame(width: 88, height: 88)
                .clipShape(Circle())
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: profileVideoResource)
                Circle()
                    .fill(Color.page)
                    .frame(width: 30, height: 30)
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
                    .overlay {
                        Image(systemName: "pencil")
                            .font(.system(size: 13, weight: .semibold))
                    }
            }
            .padding(.top, -40)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Hermes avatar")
            .accessibilityIdentifier("profile.header.avatar")

            Text("Hermes")
                .font(.title2.weight(.semibold))
                .padding(.top, 20)
                .accessibilityIdentifier("profile.header.name")
            presenceStatus
                .padding(.top, 4)
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: presence.state)
        }
    }

    /// Under the name: the green bolt when connected and idle,
    /// the red crossed bolt when the connection is gone, and,
    /// while something runs or waits, its live words in a
    /// Liquid Glass field.
    static func showsResponding(isStreaming: Bool, state: Presence) -> Bool {
        isStreaming && state != .waiting
    }

    private var responding: Bool {
        Self.showsResponding(isStreaming: chat.isStreaming, state: presence.state)
    }

    private var profileVideoResource: String {
        responding ? "Work" : presence.videoResource
    }

    @ViewBuilder private var presenceStatus: some View {
        if responding {
            HStack(spacing: 4) {
                Image(systemName: "keyboard")
                Text(LiveStatus.responding)
            }
            .font(.system(size: 16, weight: .regular))
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("profile.responding")
        } else {
            otherPresenceStatus
        }
    }

    @ViewBuilder private var otherPresenceStatus: some View {
        switch presence.state {
        case .idle:
            HStack(spacing: 6) {
                ZStack {
                    Circle().fill(Color.green).frame(width: 20, height: 20)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
                Text("Connected").font(.body)
            }
            .transition(.opacity)
        case .offline, .notSetUp:
            HStack(spacing: 6) {
                Image(systemName: "bolt.slash.fill")
                    .font(.system(size: 19))
                    .foregroundStyle(.red)
                Text(presence.state == .notSetUp ? "Not set up" : offlineText).font(.body)
            }
            .transition(.opacity)
        case .working:
            Text(liveText)
                .font(.body)
                .lineLimit(1)
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: liveText)
        case .connecting, .waiting:
            Text(liveText)
                .font(.body)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glass(in: Capsule())
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: liveText)
                .transition(.opacity)
        }
    }

    private var offlineText: String {
        if !presence.online { return "No internet" }
        if case .failed = connection.state { return "Can't reach your Mac" }
        return "is disconnected"
    }

    private var liveText: String {
        switch presence.state {
        case .connecting: return "Connecting…"
        case .waiting:
            let count = presence.openRequests.count
            return count == 1 ? "Needs your OK" : "\(count) things need you"
        default: return "Working" // Detailed live narration belongs to the chat pill.
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(ProfileTab.allCases, id: \.self) { item in
                Button {
                    haptic()
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { tab = item }
                } label: {
                    Image(systemName: item.icon)
                        .font(.system(size: 19))
                        .overlay(alignment: .topTrailing) {
                            if item == .permissions && chat.parkedApprovalCount > 0 {
                                Circle().fill(Color.orange).frame(width: 7, height: 7)
                                    .offset(x: 5, y: -3).accessibilityHidden(true)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .selectedCapsule(
                            tab == item,
                            fill: Color.activitySelection
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.title)
                .accessibilityIdentifier("profile.tab.\(item.rawValue)")
                .accessibilityValue(item == .permissions && chat.parkedApprovalCount > 0
                    ? "\(chat.parkedApprovalCount) approvals in other conversations" : "")
                .accessibilityAddTraits(tab == item ? [.isSelected] : [])
            }
        }
        .padding(5)
        .background {
            Capsule()
                .fill(Color.activityTabs)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }

    // MARK: Pages

    @ViewBuilder private var page: some View {
        switch tab {
        case .activity: activityPage
        case .permissions: permissionsPage
        case .computer: computerPage
        case .scheduled: scheduledPage
        case .identity: identityPage
        }
    }

    /// The record, newest day first.
    private var activityDays: [(day: Date, items: [ProfileActivity])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: presence.visibleActivities) { calendar.startOfDay(for: $0.date) }
        return grouped.keys.sorted(by: >).map { day in
            (day, grouped[day]!.sorted { $0.date > $1.date })
        }
    }

    private static func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    private var activityPage: some View {
        let days = activityDays
        return LazyVStack(alignment: .leading, spacing: 0) {
            if days.isEmpty {
                Text("Today").font(.body.weight(.medium)).padding(.bottom, 20)
                Text("Nothing yet. What Hermes does for you shows up here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(days, id: \.day) { group in
                Text(Self.dayTitle(group.day))
                    .font(.body.weight(.medium))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 20)
                    .padding(.top, group.day == days.first?.day ? 0 : 5)
                ForEach(group.items) { activity in
                    let shown = activity.presentation
                    let kind = ActivityArtwork.rowKind(for: activity)
                    Button { openDetail(.activity(activity.id)) } label: {
                        HStack(alignment: .top, spacing: 10) {
                            if activity.showsActivityMotion {
                                // Running rows keep their category artwork,
                                // still, as the only reference running row does
                                // (a globe for web work). No dots.
                                ActivityRowLiveArtwork(kind: kind)
                                    .id(activity.id)
                            } else {
                                ActivityRowSettledArtwork(
                                    settledKind: kind,
                                    mark: activity.rowStatusMark
                                )
                                .id(activity.id)
                            }
                            ActivityRowText(title: shown.title,
                                            subtitle: shown.visibleResult,
                                            attention: activity.dependentAttention,
                                            time: Self.rowTime(for: activity))
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 19)
                    .accessibilityLabel(Self.rowAccessibilityLabel(for: activity, presentation: shown))
                }
            }
        }
        // A title someone can see is never rewritten under them.
        .onAppear { ActivityNarrationRuntime.engine(for: presence)?.historyVisible = true }
        .onDisappear { ActivityNarrationRuntime.engine(for: presence)?.historyVisible = false }
    }

    static func stamp(for activity: ProfileActivity) -> String {
        let time = activity.date.formatted(.dateTime.hour().minute())
        guard let outcome = activity.outcome else {
            guard activity.complete, let qualifier = activity.stepQualifier else { return time }
            return "Complete · \(qualifier) · \(time)"
        }
        return "\(outcome) · \(time)"
    }

    /// B9: the main Activity row's outcome as its own element — the
    /// host's outcome word when there is one, "Complete" for a plainly
    /// finished turn, and nothing while a turn is still running (the
    /// live label above already says what it is doing).
    static func rowOutcome(for activity: ProfileActivity) -> String? {
        if let outcome = activity.outcome { return outcome }
        return activity.complete ? "Complete" : nil
    }

    /// B9: the step qualifier as its own element, apart from both the
    /// outcome and the time. Only a plainly finished turn is qualified
    /// by its steps — a host outcome stands on its own, exactly as in
    /// `detailStatusText`.
    static func rowQualifier(for activity: ProfileActivity) -> String? {
        guard activity.outcome == nil, activity.complete else { return nil }
        return activity.stepQualifier
    }

    /// B9: the main row's time as its own element — the same bare
    /// The date is already in the list section heading; each row carries
    /// only the time, in the same form as the detail ("1:32am").
    static func rowTime(for activity: ProfileActivity) -> String {
        ActivityDetail.timeStamp(for: activity, includeDay: false)
    }

    /// The row's secondary line: the semantic projection's subtitle, which
    /// never repeats the title and never lets a successful step conceal a
    /// failed or unconfirmed turn.
    static func feedSubtitle(for activity: ProfileActivity) -> String {
        activity.presentation.subtitle
    }

    /// Visual step 3: the main row's VoiceOver label: title,
    /// outcome, qualifier, description and time, in reading order, so
    /// assistive technology hears everything the row shows.
    static func rowAccessibilityLabel(for activity: ProfileActivity) -> String {
        rowAccessibilityLabel(for: activity, presentation: activity.presentation)
    }

    static func rowAccessibilityLabel(for activity: ProfileActivity, presentation: ActivityPresentation) -> String {
        var parts = [presentation.title]
        if activity.usesWeb { parts.append("Web search") }
        if let outcome = ActivityBadgeCopy.reportedOutcome(for: activity) ?? rowOutcome(for: activity) { parts.append(outcome) }
        if let qualifier = rowQualifier(for: activity) { parts.append(qualifier) }
        let visibleSummary = presentation.visibleResult
        if !visibleSummary.isEmpty, !parts.contains(visibleSummary) { parts.append(visibleSummary) }
        // Include the recorded work after the explicit outcome/qualifier,
        // even when a short error or uncertainty label replaces it visually.
        if activity.complete, let qualifier = activity.stepQualifier,
           activity.outcome == nil, !qualifier.isEmpty, !activity.summary.isEmpty,
           !parts.contains(activity.summary) { parts.append(activity.summary) }
        if let attention = activity.dependentAttention, !parts.contains(attention) {
            parts.append(attention)
        }
        parts.append(rowTime(for: activity))
        return parts.joined(separator: ", ")
    }

    /// Visual step 2: the main row's icon tells the state at a
    /// glance, in the detail page's own colour language
    /// (detailStatusColor): green for a clean finish, amber when a
    /// step failed or is unconfirmed, red for a failed / stopped /
    /// denied ending. Running work keeps the lavender circle with
    /// its working dots; a neutral host outcome keeps lavender too.
    /// No main-list reference exists, so this reuses Hermes'
    /// measured detail semantics rather than inventing a palette.
    static func rowIconColor(for activity: ProfileActivity) -> Color {
        guard activity.complete else { return .white }
        let status = activity.detailStatusColor
        return status == .secondary ? .white : status
    }

    /// The icon circle's fill: running and neutral rows keep the
    /// solid lavender; a coloured state gets the detail badge's
    /// treatment — its colour at badge opacity — so a failed row
    /// reads as a tint, not an alarm light.
    static func rowIconFill(for activity: ProfileActivity) -> Color {
        let lavender = Color(red: 0.60, green: 0.58, blue: 0.68)
        guard activity.complete else { return lavender }
        let status = activity.detailStatusColor
        return status == .secondary ? lavender : status.opacity(0.16)
    }

    /// The glyph inside the row icon: sparkles for a settled turn,
    /// an exclamation for a negative ending, nil while running
    /// (the working dots draw themselves).
    static func rowIconSymbol(for activity: ProfileActivity) -> String? {
        guard activity.complete else { return nil }
        return activity.outcomeTone == .negative ? "exclamationmark" : "sparkles"
    }

    private var requestHistory: [ProfileActivity] {
        presence.requestHistory
    }

    private var sortedPermissionHistory: [ProfileActivity] {
        requestHistory.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return String(describing: $0.id) < String(describing: $1.id)
        }
    }

    static func approvalAge(_ date: Date, relativeTo now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    private var permissionsPage: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            pendingPermissionRows("Active approvals",
                                  requests: presence.openRequests.filter { $0.request.kind == .approval && $0.request.resolved == nil })
            pendingPermissionRows("Waiting for you",
                                  requests: presence.openRequests.filter { $0.request.kind != .approval && $0.request.resolved == nil })

            if !chat.parkedApprovals.isEmpty {
                Text("Other conversations")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 4)
                Text("Open the original chat to verify and answer. These notices cannot authorize a request.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.bottom, 6)
                ForEach(chat.parkedApprovals) { item in
                    permissionRow(target: item.permissionTarget, symbol: "checkmark.shield",
                                  title: chat.approvalConversationTitle(item), detail: item.summary,
                                  decision: PermissionDecisionPresentation(outcome: item.state == .waiting
                                      ? "Waiting" : "Status unconfirmed"), time: nil) {
                        if chat.openParkedApproval(item) { onOpenApprovalChat() }
                    }
                    .accessibilityHint("Opens the original conversation")
                }
                .padding(.bottom, 8)
            }

            Text("Approvals history")
                .font(.body.weight(.medium))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 20)

            if requestHistory.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(presence.openRequests.isEmpty ? "No approvals yet" : "No past approvals yet")
                        .font(.body.weight(.medium))
                    Text("Decisions and answers will appear here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ForEach(sortedPermissionHistory) { entry in
                    approvalHistoryRow(entry)
                }
                Text("Recorded on this device. Past decisions are not proof of current permissions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
            }
        }
    }

    // one ungrouped
    // history list, 32-point service art, text at x=58, no chevrons.
    private func approvalHistoryRow(_ entry: ProfileActivity) -> some View {
        let decision = PermissionDecisionPresentation(
            outcome: entry.requestAwaitingReconciliation == true ? nil : entry.outcome)
        let description = Self.approvalHistoryDescription(entry)
        let age = Self.approvalHistoryAge(entry.date)
        return Button {
            openDetail(.history(entry.id))
        } label: {
            HStack(alignment: .top, spacing: 10) {
                ServiceIcon(target: entry.permissionTarget, symbol: entry.kind.symbol,
                            size: 32, historyStyle: true)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !description.isEmpty {
                        Text(description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("\(decision.label) · \(age)")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([entry.title, description, decision.label, age]
            .filter { !$0.isEmpty }.joined(separator: ", "))
    }

    private static func approvalHistoryDescription(_ entry: ProfileActivity) -> String {
        let summary = entry.summary
        guard let target = entry.permissionTarget?.label, !target.isEmpty,
              !entry.title.localizedCaseInsensitiveContains(target),
              !summary.localizedCaseInsensitiveContains(target) else { return summary }
        return summary.isEmpty ? target : summary + " · " + target
    }

    private static func approvalHistoryAge(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.dateTimeStyle = .numeric
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    @ViewBuilder
    private func pendingPermissionRows(_ title: String, requests: [OpenRequest]) -> some View {
        if !requests.isEmpty {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 4)
            ForEach(requests) { open in
                permissionRow(target: open.request.permissionTarget, symbol: RequestCard.symbol(for: open.request),
                              title: RequestCard.title(for: open.request), detail: open.text,
                              decision: PermissionDecisionPresentation(outcome: "Waiting"), time: nil) {
                    openDetail(.request(open.messageID))
                }
            }
            .padding(.bottom, 8)
        }
    }

    private func permissionRow(target: PermissionTarget?, symbol: String, title: String, detail: String,
                               decision: PermissionDecisionPresentation, time: String?, historical: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: historical ? CocoContentTokens.rowGap : CocoContentTokens.small) {
                ServiceIcon(target: target, symbol: symbol, size: historical ? 32 : 36)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if !detail.isEmpty && detail != title {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if let target = target?.label, target != title, target != detail {
                        Text(target)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(decision.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(historical ? Color.secondary : decision.tint)
                        if let time {
                            Text("·").accessibilityHidden(true)
                            Text(time)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !historical {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 12)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    private var computerPage: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().fill(Color.surface)
                    .frame(width: 92, height: 92)
                Image(systemName: "display")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 44)
            Text("Computer")
                .font(.title3.weight(.semibold))
            Text("Not set up yet — this one stays quiet for now.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    private var scheduledPage: some View {
        let jobs = cronStore.visibleJobs(in: identityScope)
        let upcoming = ScheduledJob.ordered(jobs, enabled: true)
        let paused = ScheduledJob.ordered(jobs, enabled: false)
        return VStack(alignment: .leading, spacing: 0) {
            if jobs.isEmpty {
                Text(scheduledEmptyText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if !upcoming.isEmpty {
                Text("Upcoming")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 14)
                ForEach(upcoming) { job in scheduledRow(job) }
            }
            if !paused.isEmpty {
                Text("Paused")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, upcoming.isEmpty ? 0 : 20)
                    .padding(.bottom, 14)
                ForEach(paused) { job in scheduledRow(job) }
            }
            if cronStore.failed && !jobs.isEmpty {
                Text("The jobs could not be refreshed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 12)
            }
            if cronStore.scope == identityScope, cronStore.internalWorkerCount > 0 {
                Text(cronStore.internalWorkerCount == 1
                     ? "1 internal personalization schedule is managed by Hermes and not shown."
                     : "\(cronStore.internalWorkerCount) internal personalization schedules are managed by Hermes and not shown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 12)
            }
            if connection.state == .connected, cronStore.scope == identityScope, cronStore.loaded {
                Button { openDetail(.newRoutine) } label: {
                    HStack(spacing: CocoContentTokens.compact) {
                        Image(systemName: "plus")
                        Text("New routine").font(CocoContentTokens.bodyMedium)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .frame(minHeight: 44)
                    .background(Color.surface, in: Capsule())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, jobs.isEmpty ? 14 : 20)
                .accessibilityIdentifier("profile.scheduled.new")
                .accessibilityHint("Creates a routine. It stays paused until you confirm activation.")
            }
        }
    }

    private func scheduledRow(_ job: ScheduledJob) -> some View {
        Button { openDetail(.job(job.id)) } label: {
            HStack(alignment: .top, spacing: CocoContentTokens.rowGap) {
                JobIcon(kind: job.kind)
                VStack(alignment: .leading, spacing: 3) {
                    Text(job.name)
                        .font(CocoContentTokens.bodyMedium)
                        .foregroundStyle(.primary)
                    Text(job.enabled ? job.next : "Paused")
                        .font(CocoContentTokens.subheadline)
                        .foregroundStyle(.secondary)
                    if job.enabled && job.cadence != "Scheduled" {
                        Text(job.cadence)
                            .font(CocoContentTokens.subheadline)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 10)
    }

    private var scheduledEmptyText: String {
        if connection.state != .connected { return "Connect your Mac to see Hermes' scheduled jobs." }
        if cronStore.scope != identityScope { return "Loading…" }
        if cronStore.failed { return "The jobs could not be loaded." }
        if !cronStore.loaded { return "Loading…" }
        return "Nothing is scheduled."
    }

    private var soulFact: String {
        guard identityStore.scope == identityScope, let soul = identityStore.soul else { return "—" }
        let words = soul.split(whereSeparator: { $0.isWhitespace }).count
        return "\(words) words"
    }

    private var memoryFact: String {
        guard identityStore.scope == identityScope, let bytes = identityStore.memoryBytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private var identityPage: some View {
        let cards = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: IdentityCardMetrics.gap))
            : AnyLayout(HStackLayout(spacing: IdentityCardMetrics.gap))
        return VStack(alignment: .leading, spacing: 0) {
            Text("Hermes")
                .font(.largeTitle.weight(.bold))
            Text("Personality and memory")
                .font(CocoContentTokens.body)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
            Text("VIBE")
                .font(CocoContentTokens.caption.weight(.semibold))
                .tracking(1.5)
                .foregroundStyle(.tertiary)
                .padding(.top, CocoContentTokens.section)
            Text(identityStore.scope == identityScope ? identityStore.vibeLabel : "Unavailable")
                .font(CocoContentTokens.body)
                .padding(.top, CocoContentTokens.tight)
            Button { openDetail(.identity(.soul)) } label: {
                HStack(spacing: CocoContentTokens.compact) {
                    Image(systemName: "pencil")
                    Text("Edit").font(CocoContentTokens.bodyMedium)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .frame(minHeight: IdentityCardMetrics.editHeight)
                .background(Color.surface, in: Capsule())
                .frame(minHeight: IdentityCardMetrics.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, CocoContentTokens.section)

            cards {
                Button { openDetail(.identity(.soul)) } label: {
                    IdentityFileCard(title: "SOUL", fact: soulFact, icon: "heart",
                                     memory: false, active: detail == nil)
                }
                .buttonStyle(.plain)
                Button { openDetail(.identity(.memory)) } label: {
                    IdentityFileCard(title: "MEMORY", fact: memoryFact, icon: "bubble.left",
                                     memory: true, active: detail == nil)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, CocoContentTokens.large)
        }
    }

    // MARK: Identity data

    /// A generation is rotated by HermesConnection on account/profile changes.
    /// The scope contains no passwords, document contents or runtime IDs.
    struct IdentityScope: Equatable {
        let owner: ConversationOwner?
        let profile: String
        let generation: UUID
        let connected: Bool

        @MainActor init(_ connection: HermesConnection) {
            owner = connection.server.map(ConversationOwner.init)
            profile = connection.currentProfile
            generation = connection.authenticationGeneration
            connected = connection.state == .connected
        }

        init(owner: ConversationOwner?, profile: String, generation: UUID, connected: Bool) {
            self.owner = owner
            self.profile = profile
            self.generation = generation
            self.connected = connected
        }

        func permitsWrite(loaded: IdentityScope?, opened: IdentityScope?) -> Bool {
            connected && owner != nil && self == loaded && self == opened
        }
    }

    /// The GET response explicitly distinguishes a missing file (valid
    /// empty starting point) from unreadable/unconfirmed content.
    struct SoulSnapshot: Equatable {
        let text: String
        let exists: Bool

        static func decode(_ data: Data) -> Self? {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let exists = object["exists"] as? Bool,
                  let content = object["content"] as? String else { return nil }
            guard exists || content.isEmpty else { return nil }
            return Self(text: content, exists: exists)
        }
    }

    @MainActor
    final class IdentityStore: ObservableObject {
        @Published private(set) var scope: IdentityScope?
        @Published private(set) var soulSnapshot: SoulSnapshot?
        @Published private(set) var memoryText: String?
        @Published private(set) var memoryBytes: Int?
        @Published private(set) var memoryTruncated = false
        @Published private(set) var loading = false
        private weak var connection: HermesConnection?
        private var loadID = UUID()

        var soul: String? { soulSnapshot?.text }
        var vibeLabel: String {
            if let soulSnapshot { return soulSnapshot.exists ? "Defined in SOUL.md" : "Not configured" }
            return loading ? "Loading…" : "Unavailable"
        }

        func load(connection: HermesConnection) async {
            let target = IdentityScope(connection)
            let id = UUID()
            loadID = id
            self.connection = connection
            scope = target
            soulSnapshot = nil
            memoryText = nil
            memoryBytes = nil
            memoryTruncated = false
            loading = target.connected
            defer { if loadID == id { loading = false } }
            guard target.connected, let server = connection.server else { return }

            func current() -> Bool {
                !Task.isCancelled && loadID == id && scope == target
                    && self.connection === connection && IdentityScope(connection) == target
            }

            if let (data, response) = try? await connection.signedRequest(
                path: "api/profiles/\(target.profile)/soul", stored: server),
               current(), (response as? HTTPURLResponse)?.statusCode == 200 {
                soulSnapshot = SoulSnapshot.decode(data)
            }
            guard current() else { return }

            // The profile-scoped file route reports both byteSize and
            // truncated. Do not treat a bounded preview as the whole file.
            if let (data, response) = try? await connection.signedRequest(
                path: "api/fs/read-text",
                query: [URLQueryItem(name: "path", value: "memories/MEMORY.md"),
                        URLQueryItem(name: "profile", value: target.profile)],
                stored: server),
               current(), (response as? HTTPURLResponse)?.statusCode == 200,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (object["binary"] as? Bool) != true,
               let text = object["text"] as? String {
                memoryText = text
                memoryTruncated = object["truncated"] as? Bool == true
                if let size = object["byteSize"] as? Int, size >= 0 {
                    memoryBytes = size
                } else if !memoryTruncated {
                    memoryBytes = text.utf8.count
                }
            }
        }

        func saveSoul(_ text: String, expected: IdentityScope) async -> Bool {
            guard let connection, let server = connection.server,
                  IdentityScope(connection).permitsWrite(loaded: scope, opened: expected),
                  soulSnapshot != nil else { return false }
            do {
                let (_, response) = try await connection.signedRequest(
                    path: "api/profiles/\(expected.profile)/soul", method: "PUT",
                    json: ["content": text], stored: server)
                guard !Task.isCancelled, self.connection === connection,
                      IdentityScope(connection).permitsWrite(loaded: scope, opened: expected),
                      (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
                soulSnapshot = SoulSnapshot(text: text, exists: true)
                return true
            } catch { return false }
        }
    }

    enum IdentityKind: String, Identifiable {
        case soul, memory
        var id: String { rawValue }
        var title: String { self == .soul ? "SOUL" : "MEMORY" }
    }

    // MARK: Detail sheets

    private func openDetail(_ newDetail: ProfileDetail) {
        haptic()
        detail = ProfileDetailPresentation(route: newDetail)
    }

    /// A delayed request settlement or editor save may only dismiss its
    /// own presentation, never a different detail opened in the meantime.
    private func closeDetail(_ presentation: ProfileDetailPresentation) {
        guard detail?.id == presentation.id else { return }
        detail = nil
    }

    @ViewBuilder private func detailContent(_ presentation: ProfileDetailPresentation) -> some View {
        switch presentation.route {
        case .activity(let id): ActivityDetail(activityID: id)
        case .request(let id): PermissionDetail(messageID: id) { closeDetail(presentation) }
        case .history(let id): HistoryDetail(activityID: id)
        case .job(let id):
            JobDetail(jobID: id) { prompt in
                guard detail?.id == presentation.id else { return }
                closeDetail(presentation)
                onDiscuss(prompt)
            }
        case .newRoutine:
            RoutineEditorView(mode: .create) { closeDetail(presentation) }
        case .identity(let kind):
            IdentityEditor(kind: kind) { closeDetail(presentation) }
        }
    }

    /// Same rectangular badge component, alignment and close control for
    /// every route; only the semantic status/title and color differ.
    @ViewBuilder private func detailBadge(_ item: ProfileDetail) -> some View {
        switch item {
        case .activity(let id):
            if let activity = presence.activity(id) {
                ActivityDetail.outcomeBadge(activity)
            }
        case .request(let id):
            let waiting = presence.openRequests.contains { $0.messageID == id }
            ProfileDetailBadge(label: waiting ? "Waiting" : "Status unconfirmed",
                               tint: waiting ? .orange : .secondary)
        case .history(let id):
            let entry = presence.requestHistoryEntry(id)
            let presentation = PermissionDecisionPresentation(
                outcome: entry?.requestAwaitingReconciliation == true ? nil : entry?.outcome)
            ProfileDetailBadge(label: presentation.label, tint: presentation.tint)
        case .job(let id):
            let job = cronStore.visibleJobs(in: identityScope).first { $0.id == id }
            ProfileDetailBadge(label: job.map { !$0.enabled ? "Paused" : $0.kind == .once ? "One time" : "Scheduled" }
                               ?? "Status unconfirmed", tint: job?.enabled == false ? .orange : .secondary)
        case .newRoutine:
            ProfileDetailBadge(label: "New routine", tint: .secondary)
        case .identity(let kind):
            ProfileDetailBadge(label: kind.title, tint: .secondary)
        }
    }
}

/// What Hermes may do without asking, read from and saved to the host.
struct PermissionSettingsView: View {
    let onBack: () -> Void
    @EnvironmentObject private var connection: HermesConnection
    @StateObject private var store = HermesApprovalStore()
    @State private var list: HermesApprovalSettings.List?
    @State private var confirmOff = false

    /// Sample values for the offline UI harness only. Saving still needs a
    /// real connection, so nothing chosen here can be stored.
    private static var fixture: HermesApprovalSettings? {
        #if DEBUG
        guard uiHarnessActive, UserDefaults.standard.string(forKey: "harnessScenario") == "permissionSettings" else { return nil }
        return HermesApprovalSettings(mode: .smart, scheduledAllowed: false, unattendedAllowed: false,
                                      allowed: ["git push"], denied: ["rm -rf *"], sitesBlocked: true, sites: ["example.com"])
        #else
        return nil
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Permissions")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("permission-settings")
                GlassCircleButton(icon: "chevron.left", label: "Back", action: onBack)
                    .accessibilityIdentifier("permission-settings-back")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let settings = Self.fixture {
                        content(settings, secure: true)
                    } else if let settings = store.settings, let scope = store.scope, scope == CocoSettingsScope(connection) {
                        content(settings, secure: scope.server.baseURL.scheme?.lowercased() == "https")
                    } else {
                        CocoSettingsStatusView(
                            status: CocoSettingsScope(connection) == nil ? .disconnected : (store.status == .failed ? .failed : .loading),
                            retry: { Task { await store.load(connection) } })
                    }
                    if let notice = store.notice, list == nil { CocoSettingsNote(notice) }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .refreshable { await store.load(connection) }
            .softVerticalScrollEdge()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(CocoSettingsStyle.page.ignoresSafeArea())
        .task(id: CocoSettingsScope(connection)) { list = nil; await store.load(connection) }
        .sheet(item: $list) { HermesApprovalListPage(list: $0, store: store) }
        .alert("Stop asking for approval?", isPresented: $confirmOff) {
            Button("Turn off", role: .destructive) { save { $0.mode = .off } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Hermes will run risky commands without checking with you. Your blocked commands still apply.")
        }
    }

    @ViewBuilder private func content(_ settings: HermesApprovalSettings, secure: Bool) -> some View {
        CocoSettingsGroup(title: "Approvals") {
            ForEach(HermesApprovalSettings.Mode.allCases) { mode in
                Button {
                    guard mode != settings.mode else { return }
                    if mode == .off { confirmOff = true } else { save { $0.mode = mode } }
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mode.title).font(.body)
                            Text(mode.detail).font(.footnote).foregroundStyle(CocoSettingsStyle.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if mode == settings.mode {
                            Image(systemName: "checkmark").font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(Color(uiColor: .systemBlue)).accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .frame(minHeight: 64).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("permission-mode-" + mode.rawValue)
                .accessibilityAddTraits(mode == settings.mode ? .isSelected : [])
                if mode != HermesApprovalSettings.Mode.allCases.last { CocoSettingsDivider(leading: 20) }
            }
        }
        .disabled(store.saving || !secure)

        CocoSettingsGroup(title: "When you're not there to ask") {
            CocoSettingsToggle(icon: "calendar.badge.clock", title: "Scheduled tasks",
                               subtitle: "Let them run risky commands", isOn: Binding(
                get: { settings.mode == .off || settings.scheduledAllowed },
                set: { value in save { $0.scheduledAllowed = value } }))
            CocoSettingsDivider(leading: 62)
            CocoSettingsToggle(icon: "bolt.horizontal", title: "Other automatic work",
                               subtitle: "Runs started by webhooks and other apps", isOn: Binding(
                get: { settings.mode == .off || settings.unattendedAllowed },
                set: { value in save { $0.unattendedAllowed = value } }))
        }
        .disabled(store.saving || !secure || settings.mode == .off)
        if settings.mode == .off {
            CocoSettingsNote("With approvals off, these always run without asking.")
        }

        CocoSettingsGroup(title: "Rules") {
            CocoSettingsRow(icon: "checkmark.circle", title: "Always allowed", trailing: "\(settings.allowed.count)",
                            action: { list = .allowed })
            CocoSettingsDivider(leading: 62)
            CocoSettingsRow(icon: "nosign", title: "Blocked commands", trailing: "\(settings.denied.count)",
                            action: { list = .denied })
            CocoSettingsDivider(leading: 62)
            CocoSettingsRow(icon: "globe", title: "Blocked websites",
                            trailing: settings.sitesBlocked ? "\(settings.sites.count)" : "Off",
                            action: { list = .sites })
        }
        CocoSettingsNote(secure
            ? "These apply to the \(connection.currentProfile) profile."
            : "Changing permissions needs an HTTPS connection to Hermes.")
    }

    private func save(_ change: @escaping (inout HermesApprovalSettings) -> Void) {
        Task { await store.save(connection, change) }
    }
}

/// A step pushed inside the activity sheet: which entry, which step.
struct StepRoute: Hashable {
    let activity: UUID
    let step: UUID
}

/// The little service mark on permission rows: a site's favicon
/// when there is a host, or the request's own symbol, on the
/// same rounded tile.
/// Locally rendered service identity. Unknown or absent metadata receives a
/// neutral symbol, never a guessed brand or a third-party favicon request.
struct ServiceIcon: View {
    var target: PermissionTarget? = nil
    var symbol: String = "globe"
    var size: CGFloat = 44
    var historyStyle = false
    @Environment(\.colorScheme) private var colorScheme

    /// Explicit provider metadata only; never infer a brand from prose.
    private var asset: String? {
        (target?.brand ?? target?.connector).flatMap(BrandIcon.asset(for:))
    }

    private var tileColor: Color {
        guard historyStyle else { return .surface }
        return colorScheme == .dark ? Color(.sRGB, white: 0.16, opacity: 1) : .surface
    }

    var body: some View {
        ZStack {
            if let asset {
                BrandTile(asset: asset, size: size)
            } else {
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).fill(tileColor)
                fallbackGlyph
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var fallbackGlyph: some View {
        let artwork = target?.fallbackArtwork ?? .generic
        if artwork == .network {
            Image(systemName: "globe")
                .font(.system(size: size * 0.53, weight: .regular))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: size * 0.29, weight: .semibold))
                        .padding(1.5)
                        .background(tileColor, in: Circle())
                        .offset(x: 2, y: 2)
                }
                .foregroundStyle(.primary)
        } else {
            let glyph: String = switch artwork {
            case .network, .web: "globe"
            case .connector: "square.grid.2x2"
            case .file: "folder"
            case .command: "terminal"
            case .generic: target?.symbol ?? symbol
            }
            Image(systemName: glyph)
                .font(.system(size: size * 0.55, weight: .regular))
                .foregroundStyle(.primary)
        }
    }
}

// BEGIN PORTABLE: activity-artwork
/// Original vector artwork for Activity rows, in one family: a muted disc
/// with a lavender glyph, plus the web globe and the success-marked
/// receipts. Drawn locally; no network resources or private app assets.
/// Every glyph's bounding box is centred on the 44 pt canvas.
struct ActivityArtwork: View {
    enum Kind: Equatable {
        case web, task, mail, reminder, routine, artifact, message, calendar
        /// Category artwork that claims no outcome (C19): mail work, schedule
        /// work, local files, code and git, helpers (delegation or background).
        case mailbox, schedule, files, code, helpers
    }
    let kind: Kind
    var size: CGFloat = 44
    /// Glyph colour, measured from the reference disc glyph (213,219,252).
    static let lavender = Color(red: 0.835, green: 0.859, blue: 0.988)
    /// The reference design disc gradient, measured top-left (120,129,147) to bottom-right
    /// (132,123,143).
    static let backdrop = LinearGradient(colors: [Color(red: 0.471, green: 0.506, blue: 0.576),
                                                   Color(red: 0.518, green: 0.482, blue: 0.561)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)

    /// The disc gradient per category: the measured reference family, each nudged
    /// a little towards its category hue so kinds stay apart at a glance.
    static func discColors(_ kind: Kind) -> (Color, Color) {
        func rgb(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(red: r / 255, green: g / 255, blue: b / 255) }
        switch kind {
        case .mailbox: return (rgb(108, 130, 162), rgb(124, 122, 154))
        case .schedule: return (rgb(140, 126, 134), rgb(134, 118, 146))
        case .files: return (rgb(122, 120, 156), rgb(140, 116, 152))
        case .code: return (rgb(104, 132, 142), rgb(120, 122, 148))
        case .helpers: return (rgb(108, 134, 126), rgb(124, 124, 144))
        default: return (rgb(120, 129, 147), rgb(132, 123, 143))
        }
    }

    var body: some View {
        Canvas { context, bounds in
            var g = context
            g.scaleBy(x: bounds.width / 44, y: bounds.height / 44)
            func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: x, y: y, width: w, height: h)
            }
            func circle(_ x: CGFloat, _ y: CGFloat, _ d: CGFloat, _ color: Color) {
                g.fill(Path(ellipseIn: rect(x, y, d, d)), with: .color(color))
            }
            func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat, _ color: Color) {
                g.fill(Path(roundedRect: rect(x, y, w, h), cornerRadius: radius), with: .color(color))
            }
            func line(_ points: [CGPoint], _ color: Color, _ width: CGFloat) {
                guard let first = points.first else { return }
                var path = Path(); path.move(to: first)
                for point in points.dropFirst() { path.addLine(to: point) }
                g.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
            let pale = Color(red: 0.95, green: 0.96, blue: 0.97)
            let gray = Color(red: 0.40, green: 0.42, blue: 0.43)
            func disc() {
                let colors = Self.discColors(kind)
                g.fill(Path(ellipseIn: rect(0, 0, 44, 44)), with: .linearGradient(
                    Gradient(colors: [colors.0, colors.1]), startPoint: .zero, endPoint: pt(44, 44)))
            }
            func stroke(_ path: Path, _ width: CGFloat = 1.8) {
                g.stroke(path, with: .color(Self.lavender),
                         style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            switch kind {
            case .task:
                disc()
                for tile in Self.taskTileRects {
                    rounded(tile.minX, tile.minY, tile.width, tile.height, 2, Self.lavender)
                }
            case .mailbox:
                // An envelope outline: x 12.5-31.5, y 15-29.
                disc()
                stroke(Path(roundedRect: rect(12.5, 15, 19, 14), cornerRadius: 2.6))
                var flap = Path()
                flap.move(to: pt(13.8, 16.6)); flap.addLine(to: pt(22, 23)); flap.addLine(to: pt(30.2, 16.6))
                stroke(flap)
            case .schedule:
                // A calendar page with binding tabs: x 13-31, y 12.5-31.
                disc()
                stroke(Path(roundedRect: rect(13, 14.5, 18, 16.5), cornerRadius: 2.8))
                rounded(13, 14.5, 18, 4.6, 2.2, Self.lavender)
                stroke(Path { $0.move(to: pt(17.5, 12.5)); $0.addLine(to: pt(17.5, 16)) })
                stroke(Path { $0.move(to: pt(26.5, 12.5)); $0.addLine(to: pt(26.5, 16)) })
                for row in 0..<2 { for col in 0..<3 {
                    circle(16.9 + CGFloat(col) * 4.1, 22 + CGFloat(row) * 4.1, 2.2, Self.lavender)
                }}
            case .files:
                // Two stacked pages, measured bbox centred on (22, 22).
                disc()
                stroke(Path(roundedRect: rect(16.8, 13.2, 13.5, 15.5), cornerRadius: 2.4), 1.6)
                var page = Path()
                page.move(to: pt(15.3, 16.2)); page.addLine(to: pt(22.3, 16.2)); page.addLine(to: pt(26.3, 20.2))
                page.addLine(to: pt(26.3, 29.2)); page.addQuadCurve(to: pt(23.8, 31.7), control: pt(26.3, 31.7))
                page.addLine(to: pt(15.3, 31.7)); page.addQuadCurve(to: pt(12.8, 29.2), control: pt(12.8, 31.7))
                page.addLine(to: pt(12.8, 18.7)); page.addQuadCurve(to: pt(15.3, 16.2), control: pt(12.8, 16.2))
                page.closeSubpath()
                g.fill(page, with: .color(Self.lavender))
                let ink = Self.discColors(kind).1
                line([pt(15.8, 24.2), pt(22.8, 24.2)], ink, 1.3)
                line([pt(15.8, 27.7), pt(20.8, 27.7)], ink, 1.3)
            case .code:
                // Angle brackets around a slash: x 12.5-31.5, y 14.5-29.5.
                disc()
                stroke(Path { $0.move(to: pt(17, 16.5)); $0.addLine(to: pt(12.5, 22)); $0.addLine(to: pt(17, 27.5)) }, 2.1)
                stroke(Path { $0.move(to: pt(27, 16.5)); $0.addLine(to: pt(31.5, 22)); $0.addLine(to: pt(27, 27.5)) }, 2.1)
                stroke(Path { $0.move(to: pt(23.8, 14.5)); $0.addLine(to: pt(20.2, 29.5)) }, 2.1)
            case .helpers:
                // One node handing work to two: x 13-31.2, y 12.3-31.7.
                disc()
                stroke(Path { $0.move(to: pt(18, 22)); $0.addLine(to: pt(28, 15.5)) }, 1.6)
                stroke(Path { $0.move(to: pt(18, 22)); $0.addLine(to: pt(28, 28.5)) }, 1.6)
                circle(13, 17.5, 9, Self.lavender)
                circle(24.8, 12.3, 6.4, Self.lavender)
                circle(24.8, 25.3, 6.4, Self.lavender)
            case .web:
                circle(0, 0, 41, Color(red: 0.70, green: 0.89, blue: 0.97))
                var land = Path()
                land.move(to: pt(11, 6))
                land.addQuadCurve(to: pt(19, 5), control: pt(16, 1))
                land.addQuadCurve(to: pt(23, 8), control: pt(20, 13))
                land.addQuadCurve(to: pt(26, 10), control: pt(25, 2))
                land.addQuadCurve(to: pt(20, 16), control: pt(29, 13))
                land.addQuadCurve(to: pt(23, 20), control: pt(17, 18))
                land.addQuadCurve(to: pt(18, 19), control: pt(26, 23))
                land.addQuadCurve(to: pt(22, 24), control: pt(15, 17))
                land.addQuadCurve(to: pt(26, 28), control: pt(28, 24))
                land.addQuadCurve(to: pt(20, 37), control: pt(25, 32))
                land.addQuadCurve(to: pt(17, 29), control: pt(16, 33))
                land.addQuadCurve(to: pt(12, 21), control: pt(16, 23))
                land.addQuadCurve(to: pt(11, 6), control: pt(5, 13))
                land.closeSubpath()
                g.fill(land, with: .color(Color(red: 0.15, green: 0.61, blue: 0.92)))
                circle(23, 23, 21, Color(red: 0.16, green: 0.32, blue: 0.72))
                let ice = Color(red: 0.75, green: 0.91, blue: 1)
                g.stroke(Path(ellipseIn: rect(29, 28, 7, 7)), with: .color(ice), lineWidth: 1.7)
                line([pt(35, 34), pt(38.5, 37.5)], ice, 1.7)
            case .mail:
                g.fill(Path(roundedRect: rect(2, 5, 39, 31), cornerRadius: 5.5), with: .linearGradient(
                    Gradient(colors: [.white, Color(red: 0.84, green: 0.85, blue: 0.86)]), startPoint: pt(0, 5), endPoint: pt(0, 36)))
                var folds = Path(); folds.move(to: pt(3, 35)); folds.addLine(to: pt(21, 17)); folds.addLine(to: pt(40, 35))
                g.stroke(folds, with: .color(.gray.opacity(0.18)), lineWidth: 1)
                var flap = Path(); flap.move(to: pt(3, 9)); flap.addLine(to: pt(18, 23)); flap.addQuadCurve(to: pt(25, 23), control: pt(21.5, 27)); flap.addLine(to: pt(40, 9)); flap.closeSubpath()
                g.fill(flap, with: .linearGradient(Gradient(colors: [.white, pale]), startPoint: pt(0, 7), endPoint: pt(0, 27)))
                circle(25, 23, 19, Color(red: 0.18, green: 0.65, blue: 0.21))
                line([pt(30, 32), pt(34, 36), pt(40, 28)], .white, 1.9)
            case .artifact:
                // Standalone dimensional page with a folded corner and
                // lavender/ice tiles.
                var page = Path()
                page.move(to: pt(11, 3))
                page.addLine(to: pt(29, 3))
                page.addLine(to: pt(38, 13))
                page.addLine(to: pt(38, 35))
                page.addQuadCurve(to: pt(32, 41), control: pt(38, 41))
                page.addLine(to: pt(11, 41))
                page.addQuadCurve(to: pt(5, 35), control: pt(5, 41))
                page.addLine(to: pt(5, 9))
                page.addQuadCurve(to: pt(11, 3), control: pt(5, 3))
                page.closeSubpath()
                g.fill(page, with: .linearGradient(
                    Gradient(colors: [Color(red: 0.43, green: 0.53, blue: 0.65), Color(red: 0.53, green: 0.48, blue: 0.62)]),
                    startPoint: pt(5, 3), endPoint: pt(38, 41)))
                var fold = Path()
                fold.move(to: pt(29, 3)); fold.addLine(to: pt(38, 13))
                fold.addLine(to: pt(33, 13)); fold.addQuadCurve(to: pt(29, 9), control: pt(29, 13)); fold.closeSubpath()
                g.fill(fold, with: .color(.white.opacity(0.42)))
                for row in 0..<2 { for col in 0..<2 {
                    rounded(13 + CGFloat(col) * 9, 21 + CGFloat(row) * 8, 8, 6.5, 1.6,
                            row == 0 && col == 0 ? Color(red: 0.82, green: 0.93, blue: 1) : Self.lavender)
                }}
            case .message:
                circle(2, 2, 40, pale)
                var bubble = Path()
                bubble.addEllipse(in: rect(12, 13, 22, 17))
                var tail = Path()
                tail.move(to: pt(16, 25)); tail.addLine(to: pt(13, 31))
                tail.addQuadCurve(to: pt(23, 28), control: pt(18, 31)); tail.closeSubpath()
                g.fill(tail, with: .color(gray))
                g.fill(bubble, with: .color(gray))
            case .reminder:
                circle(2, 2, 40, pale)
                g.draw(Text(Image(systemName: "bell.fill")).font(.system(size: 21, weight: .medium))
                    .foregroundColor(gray), at: pt(22, 22))
            case .calendar:
                rounded(2, 5, 39, 33, 6, Color(red: 0.87, green: 0.89, blue: 0.90))
                rounded(4, 12, 35, 23, 4, .white)
                for row in 0..<3 { for col in 0..<5 where row > 0 || col > 0 {
                    circle(7 + CGFloat(col) * 5.5, 15 + CGFloat(row) * 6, 2.1, gray.opacity(0.8))
                }}
                circle(25, 24, 19, Color(red: 0.92, green: 0.68, blue: 0.16))
                line([pt(31, 33), pt(34.5, 33), pt(34.5, 27)], Color(red: 0.37, green: 0.25, blue: 0.08), 1.8)
            case .routine:
                circle(1, 1, 42, Color(red: 0.86, green: 0.87, blue: 0.88))
                circle(2, 2, 40, pale)
                for i in 0..<60 {
                    let a = CGFloat(i) * .pi / 30
                    let outer: CGFloat = 19.5, inner: CGFloat = i % 5 == 0 ? 17 : 18.6
                    line([pt(22 + sin(a) * inner, 22 - cos(a) * inner), pt(22 + sin(a) * outer, 22 - cos(a) * outer)], gray.opacity(i % 5 == 0 ? 0.36 : 0.16), i % 5 == 0 ? 0.6 : 0.4)
                }
                line([pt(12.5, 22), pt(22, 22), pt(22, 10)], gray, 2.6)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// Four equal squares and equal gaps, exactly centered on the 44pt canvas.
    static var taskTileRects: [CGRect] {
        let side: CGFloat = 8
        let gap: CGFloat = 2
        let origin = (44 - (side * 2 + gap)) / 2
        return (0..<2).flatMap { row in
            (0..<2).map { col in
                CGRect(x: origin + CGFloat(col) * (side + gap),
                       y: origin + CGFloat(row) * (side + gap),
                       width: side, height: side)
            }
        }
    }

    /// The artwork's name for the DEBUG geometry probe and tests.
    var probeName: String {
        switch kind {
        case .web: "research"
        case .task: "task"
        case .mail: "mail-sent"
        case .reminder: "reminder"
        case .routine: "routine"
        case .artifact: "artifact"
        case .message: "message"
        case .calendar: "calendar"
        case .mailbox: "mail"
        case .schedule: "schedule"
        case .files: "files"
        case .code: "code"
        case .helpers: "helpers"
        }
    }
}
// END PORTABLE: activity-artwork

extension ActivityArtwork {
    /// The artwork a list row shows, running or settled (C19). Success-marked
    /// artwork still needs a confirmed receipt (`confirmedKind`); otherwise
    /// the row shows its category from the operations it actually ran:
    /// web work the globe (while running as well as after), mail and
    /// schedule work their neutral glyphs, local reading and file edits the
    /// files glyph, commands and git the code glyph, delegated or background
    /// work the helpers glyph, and anything else the general task tiles.
    static func rowKind(for activity: ProfileActivity) -> Kind {
        if let confirmed = confirmedKind(for: activity) { return confirmed }
        if activity.usesWeb { return .web }
        guard let work = activity.work else { return .task }
        return categoryKind(ActivityCategory.classify(work), work: work)
    }

    /// The neutral category artwork; it never implies an outcome.
    static func categoryKind(_ category: ActivityCategory, work: ActivityWork) -> Kind {
        switch category {
        case .research: return .files
        case .email: return .mailbox
        case .scheduling: return .schedule
        case .development:
            let visible = work.calls.filter { $0.planning != true && $0.housekeeping != true }
            return visible.contains(where: { $0.operationKind == .command }) ? .code : .files
        case .sourceControl: return .code
        case .delegation, .background: return .helpers
        case .messaging, .general: return .task
        }
    }

    /// Success-specific artwork (sent mail, a scheduled reminder or
    /// routine, a written artifact, a delivered message) needs a confirmed
    /// operation receipt; everything else follows the record's semantic
    /// category, with the neutral task artwork as the fallback.
    /// Kept for its existing callers and tests; rows use `rowKind`.
    static func settledKind(for activity: ProfileActivity) -> Kind {
        if let confirmed = confirmedKind(for: activity) { return confirmed }
        guard let work = activity.work else { return activity.usesWeb ? .web : .task }
        let category = ActivityCategory.classify(work)
        // The research artwork means looking things up; an investigation
        // of local files keeps the general artwork.
        if category == .research, !activity.usesWeb { return .task }
        return neutralKind(for: category)
    }

    /// Category artwork that claims no outcome. Email, scheduling and
    /// messaging have only success-marked artwork, so without a confirmed
    /// receipt they keep the neutral task artwork.
    /// Kept for its existing tests; rows use `categoryKind`.
    static func neutralKind(for category: ActivityCategory) -> Kind {
        switch category {
        case .research: .web
        case .development, .email, .scheduling, .messaging, .sourceControl, .delegation, .background, .general: .task
        }
    }

    private static func confirmedKind(for activity: ProfileActivity) -> Kind? {
        if activity.complete, (activity.outcome == nil || activity.outcomeTone == .positive),
           let work = activity.work, work.phase == .complete {
            // A confirmed specialized action remains that action when the
            // exact tool receipt was recovered from host history, or another
            // step in the same completed turn failed. Unknown and failed
            // actions never receive a success-marked icon.
            for call in work.orderedCalls.reversed() where call.result?.verdict == .succeeded
                    && call.result?.processID == nil && call.planning != true && call.housekeeping != true {
                switch call.iconKind {
                case .mail: return .mail
                case .reminder: return .reminder
                case .routine: return .routine
                case .artifact:
                    if call.result?.confirmedArtwork == .artifact { return .artifact }
                case .message:
                    if call.result?.confirmedArtwork == .message { return .message }
                case .web, nil: continue
                }
            }
        }
        return nil
    }
}

/// Leading 44 pt artwork of a running row: its normal category artwork,
/// still. The only reference running row shows its globe with no spinner or dots,
/// so live rows animate nothing (no motion to stop for Reduce Motion or an
/// inactive scene). The DEBUG probe keeps naming the live state.
private struct ActivityRowLiveArtwork: View, Equatable {
    let kind: ActivityArtwork.Kind

    var body: some View {
        ActivityArtwork(kind: kind)
            .modifier(ActivityArtworkProbe(name: "working"))
    }
}

/// Leading 44pt settled artwork with a subtle semantic status dot on failed
/// or partial/unconfirmed outcomes. Zero animations on settled rows.
private struct ActivityRowSettledArtwork: View, Equatable {
    let settledKind: ActivityArtwork.Kind
    let mark: ProfileActivity.RowStatusMark?

    var body: some View {
        let artwork = ActivityArtwork(kind: settledKind)
        artwork
            .overlay(alignment: .bottomTrailing) {
                if let dotColor = semanticDotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
                        .offset(x: -1, y: -1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .modifier(ActivityArtworkProbe(name: artwork.probeName))
    }

    private var semanticDotColor: Color? {
        switch mark {
        case .failed: Color.red
        case .unconfirmed: Color.orange
        case nil: nil
        }
    }
}

/// The row artwork is decorative and hidden from assistive technology. In
/// the DEBUG UI harness only, an invisible element carries its frame and
/// kind so native tests can assert the row geometry and artwork choice.
struct ActivityArtworkProbe: ViewModifier {
    let name: String

    func body(content: Content) -> some View {
        #if DEBUG
        if uiHarnessActive {
            content.overlay {
                Color.white.opacity(0.001)
                    .accessibilityElement()
                    .accessibilityLabel("Artwork \(name)")
                    .accessibilityIdentifier("activity.row.artwork")
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Schedule category and execution result are independent. Drawn
/// natively in SwiftUI.
struct JobIcon: View {
    let kind: JobKind
    var body: some View {
        Group {
            switch kind {
            case .interval:
                ActivityArtwork(kind: .routine, size: 38)
            case .calendar:
                ActivityArtwork(kind: .calendar, size: 40)
                    .offset(x: -1, y: -1)
            case .once:
                ActivityArtwork(kind: .reminder, size: 40)
            case .unknown:
                Image(systemName: "calendar")
                    .font(.system(size: 23, weight: .regular))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .accessibilityHidden(true)
    }
}

/// Card-specific metrics are separate from the protected profile shell.
enum IdentityCardMetrics {
    static let height: CGFloat = 150
    static let gap: CGFloat = 14
    static let radius: CGFloat = 16
    static let editHeight: CGFloat = 36
    static let hitTarget: CGFloat = 44
}

private struct IdentityFileCard: View {
    let title: String
    let fact: String
    let icon: String
    let memory: Bool
    let active: Bool
    @ScaledMetric(relativeTo: .body) private var height = IdentityCardMetrics.height

    var body: some View {
        VStack(alignment: .leading, spacing: CocoContentTokens.tight) {
            Text(title)
                .font(.title3.weight(.semibold))
            Text("ACCESS WITH CARE")
                .font(.system(.caption, design: .monospaced).weight(.medium))
                .tracking(0.5)
            Spacer(minLength: CocoContentTokens.compact)
            HStack(alignment: .bottom, spacing: CocoContentTokens.compact) {
                Text(fact)
                    .font(.system(.footnote, design: .monospaced).weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: icon)
                    .font(.body.weight(.regular))
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.white)
        .padding(CocoContentTokens.inset)
        .frame(maxWidth: .infinity, minHeight: height, alignment: .topLeading)
        .background {
            IdentityFlow(memory: memory, active: active)
        }
        .clipShape(RoundedRectangle(cornerRadius: IdentityCardMetrics.radius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: IdentityCardMetrics.radius, style: .continuous))
    }
}

/// Native nine-control-point mesh, not a port of the Android bitmap renderer.
/// Selects a hue family and varies nine HSV colors.
/// Palette identity is held separately from the animated geometry.
enum IdentityMeshGeometry {
    static let gridSize = 3
    static let frameInterval: TimeInterval = 1.0 / 30.0

    static func points(at seconds: TimeInterval, memory: Bool) -> [SIMD2<Float>] {
        let t = (seconds.isFinite ? seconds : 0) * (memory ? 0.94 : 0.85)
        let offset = memory ? 1.7 : 0.0
        func wave(_ frequency: Double, _ phase: Double, _ amplitude: Double) -> Float {
            Float(0.5 + amplitude * sin(t * frequency + phase + offset))
        }
        // Keep edge control points on their edges; interior control point
        // motion is bounded to prevent an inverted or folded mesh.
        return [
            SIMD2(0, 0), SIMD2(wave(1.2, 0, 0.17), 0), SIMD2(1, 0),
            SIMD2(0, wave(1.0, 1.5, 0.17)),
            SIMD2(wave(0.9, 3.0, 0.13), wave(0.8, 4.5, 0.13)),
            SIMD2(1, wave(1.1, 6.0, 0.17)),
            SIMD2(0, 1), SIMD2(wave(0.9, 7.5, 0.17), 1), SIMD2(1, 1)
        ]
    }

}

/// Mirrors the reference design's generateSoulPalette, generateMemoryPalette and
/// generateGradientColors: one base hue per card, nine independent HSV
/// samples with wraparound at the red boundary.
struct IdentityPalette: Equatable {
    struct Stop: Equatable {
        let hue: Double
        let saturation: Double
        let brightness: Double
    }

    let baseHue: Double
    let stops: [Stop]

    static func hueFamilies(memory: Bool) -> [Double] {
        memory ? [0.02, 0.55, 0.75, 0.35, 0.15] : [0.08, 0.15, 0.02, 0.55, 0.8]
    }

    static func wrappedHue(_ hue: Double) -> Double {
        let remainder = hue.truncatingRemainder(dividingBy: 1)
        return remainder < 0 ? remainder + 1 : remainder
    }

    static func random(memory: Bool) -> Self {
        var generator = SystemRandomNumberGenerator()
        return random(memory: memory, using: &generator)
    }

    static func random<R: RandomNumberGenerator>(memory: Bool, using generator: inout R) -> Self {
        let families = hueFamilies(memory: memory)
        let base = families[Int.random(in: families.indices, using: &generator)]
        let saturation = memory ? 0.60..<0.95 : 0.15..<0.45
        let brightness = memory ? 0.25..<0.75 : 0.40..<0.70
        let stops = (0..<9).map { _ in
            Stop(hue: wrappedHue(base + Double.random(in: -0.05..<0.05, using: &generator)),
                 saturation: Double.random(in: saturation, using: &generator),
                 brightness: Double.random(in: brightness, using: &generator))
        }
        return Self(baseHue: base, stops: stops)
    }

    var colors: [Color] {
        stops.map { Color(hue: $0.hue, saturation: $0.saturation, brightness: $0.brightness) }
    }
}

private struct IdentityFlow: View {
    let memory: Bool
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var epoch = Date()
    // Like Compose remember, SwiftUI retains this value for the mounted
    // card's identity. Timeline ticks, text updates and a covered detail
    // never regenerate the palette. A newly mounted card gets a new one.
    @State private var palette: IdentityPalette

    init(memory: Bool, active: Bool) {
        self.memory = memory
        self.active = active
        _palette = State(initialValue: IdentityPalette.random(memory: memory))
    }

    var body: some View {
        let paused = !active || reduceMotion || scenePhase != .active
        let colors = palette.colors
        TimelineView(.animation(minimumInterval: IdentityMeshGeometry.frameInterval, paused: paused)) { context in
            MeshGradient(width: IdentityMeshGeometry.gridSize, height: IdentityMeshGeometry.gridSize,
                         points: IdentityMeshGeometry.points(at: paused ? 0 : context.date.timeIntervalSince(epoch), memory: memory),
                         colors: colors)
                // Retain the existing readability overlay; verify the
                // brightest randomized variants during native comparison.
                .overlay { Color.black.opacity(memory ? 0.08 : 0.23) }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
