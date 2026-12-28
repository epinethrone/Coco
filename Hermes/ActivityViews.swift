import SwiftUI

// BEGIN PORTABLE: activity-style
// Everything between the PORTABLE markers depends only on SwiftUI, so the
// Activity render harness can compile it on macOS. Keep app types out.

/// Colour, type and line-pitch roles for the Activity list, the detail sheet
/// and the step detail. Dark values are measured from reference
/// screenshots; light mode has no reference, so its values are derived by
/// role and keep at least 4.5:1 for text on white (3:1 for rings and
/// chevrons). Increased Contrast lifts every quiet role.
enum ActivityStyle {
    /// One adaptive role. Resolved from the environment, so the same layout
    /// serves light, dark and Increased Contrast without a duplicate tree.
    struct Tone: ShapeStyle, Hashable {
        let dark: UInt32
        let light: UInt32
        var darkIncreased: UInt32? = nil
        var lightIncreased: UInt32? = nil

        func color(_ scheme: ColorScheme, increased: Bool = false) -> Color {
            let hex = scheme == .dark ? (increased ? darkIncreased ?? dark : dark)
                                      : (increased ? lightIncreased ?? light : light)
            return Color(.sRGB, red: Double((hex >> 16) & 0xFF) / 255,
                         green: Double((hex >> 8) & 0xFF) / 255,
                         blue: Double(hex & 0xFF) / 255, opacity: 1)
        }

        func resolve(in environment: EnvironmentValues) -> Color {
            color(environment.colorScheme, increased: environment.colorSchemeContrast == .increased)
        }
    }

    /// Step titles, step findings and the first-person paragraph (#A0A0A0).
    static let secondary = Tone(dark: 0xA0A0A0, light: 0x5E5E63, darkIncreased: 0xC8C8CC, lightIncreased: 0x3C3C40)
    /// The detail time under the result line (#A3A2A8).
    static let detailTime = Tone(dark: 0xA3A2A8, light: 0x6A6A70, darkIncreased: 0xC8C8CC, lightIncreased: 0x48484C)
    /// The list row's result line (#94969A).
    static let rowSubtitle = Tone(dark: 0x94969A, light: 0x5E5E63, darkIncreased: 0xC0C1C5, lightIncreased: 0x3C3C40)
    /// The list row's time (#646568). The reference design's own dark value is quiet;
    /// Increased Contrast lifts it to a readable gray.
    static let rowTime = Tone(dark: 0x646568, light: 0x6E6E73, darkIncreased: 0x9A9AA0, lightIncreased: 0x48484C)
    /// Confirmed step ring (#56AE62).
    static let ringSuccess = Tone(dark: 0x56AE62, light: 0x2F8A3E, darkIncreased: 0x7ACB85, lightIncreased: 0x1F6B2C)
    /// Failed step ring (#C5504B).
    static let ringFailure = Tone(dark: 0xC5504B, light: 0xC0392F, darkIncreased: 0xE07A74, lightIncreased: 0x9A2A22)
    /// A running step. No reference sample; the system orange family, muted.
    static let ringRunning = Tone(dark: 0xD9913A, light: 0xB86A00, darkIncreased: 0xF0AE5E, lightIncreased: 0x8F5200)
    /// A step with no confirmed outcome: an empty quiet ring.
    static let ringPending = Tone(dark: 0x6A6A6E, light: 0x9A9AA0, darkIncreased: 0x8E8E93, lightIncreased: 0x6A6A70)
    /// The dotted MAIN connector (about #525252 on the #292929 sheet).
    static let rail = Tone(dark: 0x535353, light: 0xC4C4C8, darkIncreased: 0x77777B, lightIncreased: 0x8E8E93)
    /// Step chevron (#7F7F82).
    static let chevron = Tone(dark: 0x7F7F82, light: 0x8A8A8F, darkIncreased: 0xA5A5AA, lightIncreased: 0x5E5E63)
    /// Inline code in the step detail: monospaced and quieter than prose.
    static let inlineCode = Tone(dark: 0x9C9CA0, light: 0x5A5A60, darkIncreased: 0xC0C0C4, lightIncreased: 0x3C3C40)

    // Line pitch as a multiple of the font's point size, so Dynamic Type
    // scales it with the text (`lineHeight(.multiple)` multiplies the size).
    /// 15 pt copy at 18.7 pt (row result, detail result and paragraph, step prose).
    static let copyPitch: CGFloat = 1.246
    /// 17 pt detail title at 20.7 pt.
    static let titlePitch: CGFloat = 1.218
    /// 13 pt semibold step title at 16 pt.
    static let stepTitlePitch: CGFloat = 1.231
    /// 13 pt step finding at 18.7 pt.
    static let stepDetailPitch: CGFloat = 1.44
    /// 15 pt step-detail bullets at 21.7 pt.
    static let bulletPitch: CGFloat = 1.447
    /// 17 pt step-detail title at 24 pt.
    static let stepPageTitlePitch: CGFloat = 1.41

    enum Fonts {
    #if os(iOS)
    static let rowTitle = Font.body.weight(.medium)
    static let rowCopy = Font.subheadline
    static let detailTitle = Font.headline.weight(.semibold)
    static let detailCopy = Font.subheadline
    static let detailTime = Font.footnote
    static let stepTitle = Font.footnote.weight(.semibold)
    static let stepCopy = Font.footnote
    static let heading = Font.system(.footnote, design: .monospaced).weight(.medium)
    static let copyCode = Font.system(.subheadline, design: .monospaced)
    static let quiet = Font.footnote
    static let quietCode = Font.system(.footnote, design: .monospaced)
    #else
    // The macOS render harness only: the iOS Large text-style sizes, so a
    // render is comparable with the iPhone screenshots. Not app code.
    static let rowTitle = Font.system(size: 17, weight: .medium)
    static let rowCopy = Font.system(size: 15)
    static let detailTitle = Font.system(size: 17, weight: .semibold)
    static let detailCopy = Font.system(size: 15)
    static let detailTime = Font.system(size: 13)
    static let stepTitle = Font.system(size: 13, weight: .semibold)
    static let stepCopy = Font.system(size: 13)
    static let heading = Font.system(size: 13, weight: .medium, design: .monospaced)
    static let copyCode = Font.system(size: 15, design: .monospaced)
    static let quiet = Font.system(size: 13)
    static let quietCode = Font.system(size: 13, design: .monospaced)
    #endif
    }

    /// Inline code (`like this`) as code, in the quieter code tone; nothing
    /// else in the copy is interpreted as Markdown.
    static func inlineCode(_ text: String, scheme: ColorScheme, increased: Bool = false,
                           code: Font = Fonts.copyCode) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var parsed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        let tone = Self.inlineCode.color(scheme, increased: increased)
        for run in parsed.runs where run.inlinePresentationIntent?.contains(.code) == true {
            parsed[run.range].font = code
            parsed[run.range].foregroundColor = tone
        }
        return parsed
    }
}

/// The state a MAIN ring shows. Mirrors `ProfileStep.StepState` (mapped at
/// the call site) plus the plan's own intent states.
enum ActivityRingState: Equatable {
    case done, failed, running, pending
    /// A plan item the agent marked done: intent, not a confirmed result,
    /// so it never wears the green success ring.
    case planned
}

/// The 18 pt MAIN ring: green check for a confirmed step, red cross for a
/// failure, an orange ring while running and an empty quiet ring otherwise.
struct ActivityStepRing: View {
    let state: ActivityRingState

    var body: some View {
        ZStack {
            switch state {
            case .done:
                Circle().strokeBorder(ActivityStyle.ringSuccess, lineWidth: 1.5)
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(ActivityStyle.ringSuccess)
            case .failed:
                Circle().strokeBorder(ActivityStyle.ringFailure, lineWidth: 1.5)
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(ActivityStyle.ringFailure)
            case .running:
                Circle().strokeBorder(ActivityStyle.ringRunning, lineWidth: 1.5)
            case .pending:
                Circle().strokeBorder(ActivityStyle.ringPending, lineWidth: 1.5)
            case .planned:
                Circle().strokeBorder(ActivityStyle.ringPending, lineWidth: 1.5)
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(ActivityStyle.ringPending)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}

/// Spacing measured from the reference list, detail and step-detail screenshots
/// tuned against the render harness.
enum ActivityMetrics {
    /// List row: title to result line, result line to time.
    static let rowTitleToSubtitle: CGFloat = 2
    static let rowSubtitleToTime: CGFloat = 2.5
    /// Detail: title to result line (D4) and result line to time (D6).
    static let titleToResult: CGFloat = 12.5
    static let resultToTime: CGFloat = 10.5
    /// Detail: time to the first divider (D7).
    static let timeToDivider: CGFloat = 15.5
    /// MAIN step: title to its finding (D16) and the gap under each row (D17).
    static let stepTitleToDetail: CGFloat = 5.7
    static let stepRowGap: CGFloat = 13.5
    /// Step detail: title to prose (S2), prose to bullets and between bullets (S4).
    static let stepTitleToProse: CGFloat = 4.7
    static let proseToBullets: CGFloat = 18.7
    static let bulletGap: CGFloat = 12
}

/// One list row's text column: the goal, its result line and the time.
struct ActivityRowText: View {
    let title: String
    let subtitle: String
    var attention: String? = nil
    let time: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(ActivityStyle.Fonts.rowTitle)
                .foregroundStyle(.primary)
                .lineHeight(.multiple(factor: ActivityStyle.titlePitch))
                .fixedSize(horizontal: false, vertical: true)
                .lineLimit(2)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(ActivityStyle.Fonts.rowCopy)
                    .foregroundStyle(ActivityStyle.rowSubtitle)
                    .lineHeight(.multiple(factor: ActivityStyle.copyPitch))
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(2)
                    .padding(.top, ActivityMetrics.rowTitleToSubtitle)
            }
            if let attention, attention != subtitle {
                Text(attention)
                    .font(ActivityStyle.Fonts.rowCopy)
                    .foregroundStyle(ActivityStyle.rowSubtitle)
                    .lineHeight(.multiple(factor: ActivityStyle.copyPitch))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, ActivityMetrics.rowTitleToSubtitle)
            }
            Text(time)
                .font(ActivityStyle.Fonts.rowCopy)
                .foregroundStyle(ActivityStyle.rowTime)
                .lineHeight(.multiple(factor: ActivityStyle.copyPitch))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, ActivityMetrics.rowSubtitleToTime)
        }
    }
}

/// The detail header under the badge: the goal, the one-line result in the
/// primary colour, then the time.
struct ActivityDetailHeader: View {
    let title: String
    let result: String?
    let time: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(ActivityStyle.Fonts.detailTitle)
                .foregroundStyle(.primary)
                .lineHeight(.multiple(factor: ActivityStyle.titlePitch))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, -3)
            if let result {
                Text(result)
                    .font(ActivityStyle.Fonts.detailCopy)
                    .foregroundStyle(.primary)
                    .lineHeight(.multiple(factor: ActivityStyle.copyPitch))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, ActivityMetrics.titleToResult)
                    .accessibilityIdentifier("activity.subtitle")
            }
            Text(time)
                .font(ActivityStyle.Fonts.detailTime)
                .foregroundStyle(ActivityStyle.detailTime)
                .padding(.top, result == nil ? ActivityMetrics.titleToResult : ActivityMetrics.resultToTime)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The first-person account between the two dividers, in the secondary gray.
struct ActivityDetailParagraph: View {
    let text: String

    var body: some View {
        Text(text)
            .font(ActivityStyle.Fonts.detailCopy)
            .foregroundStyle(ActivityStyle.secondary)
            .lineHeight(.multiple(factor: ActivityStyle.copyPitch))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)
            .padding(.bottom, 14)
            .accessibilityIdentifier("activity.summary")
    }
}

/// The monospaced MAIN heading.
struct ActivityMainHeading: View {
    var title = "MAIN"

    var body: some View {
        Text(title)
            .font(ActivityStyle.Fonts.heading)
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
            .padding(.top, 16)
            .padding(.bottom, 15)
    }
}

/// One row of the single MAIN timeline: its ring, then its content, with
/// the dotted connector drawn inside the measured row so wrapped text
/// extends the rail down to the next ring.
struct ActivityTimelineRow<Icon: View, Content: View>: View {
    let isLast: Bool
    @ViewBuilder var icon: Icon
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            icon.frame(width: 18, height: 18).accessibilityHidden(true)
            content.padding(.top, 1)
        }
        .frame(minHeight: 34, alignment: .top)
        .padding(.bottom, ActivityMetrics.stepRowGap)
        .background(alignment: .topLeading) {
            if !isLast {
                // The reference design: first dash 6 pt under the ring, the line stops 2-4 pt
                // above the next ring.
                DashedRail()
                    .stroke(ActivityStyle.rail, style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    .frame(width: 1)
                    .padding(.leading, 8.5)
                    .padding(.top, 24)
                    .padding(.bottom, 3)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// A MAIN row's text: a gray semibold title, an optional one-line finding,
/// the files the step delivered, and the chevron when it opens a detail.
struct ActivityStepLabel: View {
    let title: String
    var detail: String? = nil
    /// A failure count on a group row reads in the failure colour.
    var detailIsFailure = false
    var files: [String] = []
    var showsChevron = true
    var chevronAngle: Double = 0
    var strikethrough = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(ActivityStyle.Fonts.stepTitle)
                    .foregroundStyle(ActivityStyle.secondary)
                    .lineHeight(.multiple(factor: ActivityStyle.stepTitlePitch))
                    .fixedSize(horizontal: false, vertical: true)
                    .strikethrough(strikethrough)
                if let detail {
                    Text(detail)
                        .font(ActivityStyle.Fonts.stepCopy)
                        .foregroundStyle(detailIsFailure ? ActivityStyle.ringFailure : ActivityStyle.secondary)
                        .lineHeight(.multiple(factor: ActivityStyle.stepDetailPitch))
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(2)
                        .padding(.top, ActivityMetrics.stepTitleToDetail)
                }
                ForEach(Array(files.enumerated()), id: \.offset) { _, name in
                    Label {
                        Text(name).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: "doc.text")
                    }
                    .labelStyle(.titleAndIcon)
                    .font(ActivityStyle.Fonts.stepCopy)
                    .foregroundStyle(ActivityStyle.secondary)
                    .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ActivityStyle.chevron)
                    .rotationEffect(.degrees(chevronAngle))
                    .padding(.top, 2)
                    .padding(.trailing, 4)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Raw technical facts (a command line, where it ran, duration, exit code)
/// behind one quiet disclosure, never as the content.
struct ActivityTechnicalDisclosure: View {
    struct Entry: Hashable {
        var label: String
        var value: String
        var monospaced = true
    }

    let entries: [Entry]
    var title = "Technical details"
    @State var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Text(title)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .font(ActivityStyle.Fonts.quiet)
                .foregroundStyle(ActivityStyle.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint(open ? "Hides the technical details" : "Shows the technical details")
            .accessibilityIdentifier("activity.technical.toggle")
            if open {
                ForEach(entries, id: \.self) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.label)
                            .font(ActivityStyle.Fonts.quiet)
                            .foregroundStyle(ActivityStyle.secondary)
                        Text(entry.value)
                            .font(entry.monospaced ? ActivityStyle.Fonts.quietCode : ActivityStyle.Fonts.quiet)
                            .foregroundStyle(ActivityStyle.inlineCode)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Connector drawn in the measured row, so wrapped text extends the rail
/// instead of leaving a gap between a fixed-height rail and the next icon.
struct DashedRail: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
    }
}

/// The profile card toolbar uses the same outcome/title badge everywhere.
struct ProfileDetailBadge: View {
    let label: String
    let tint: Color
    var identifier = "profile.detail.badge"

    var body: some View {
        Text(label)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier(identifier)
    }
}

/// The Activity outcome badge with a visible qualifier (C13): the outcome
/// word keeps its own element and identifier, the qualifier sits beside it
/// inside the same shared badge geometry as `ProfileDetailBadge`.
struct ActivityQualifiedBadge: View {
    let label: String
    let qualifier: String
    let tint: Color
    var labelValue: String? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            Text(label)
                .fixedSize()
                .accessibilityValue(labelValue ?? qualifier)
                .accessibilityIdentifier("activity.outcome")
            Text(" · " + qualifier)
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityLabel(qualifier)
                .accessibilityIdentifier("activity.outcome.qualifier")
        }
        .font(.footnote.weight(.semibold))
        // The qualifier is words that matter, so in light mode the text is
        // darkened from the tint until it reads on the pale badge fill.
        .foregroundStyle(scheme == .dark ? tint : tint.mix(with: .black, by: 0.5))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
    }
}
// END PORTABLE: activity-style

struct ActivityDetail: View {
    let activityID: UUID
    @EnvironmentObject private var presence: PresenceStore
    @EnvironmentObject private var chat: HermesChat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Status-check groups the person opened. Collapsed is the default.
    @State private var expandedGroups: Set<UUID> = []

    var body: some View {
        if let activity = presence.activity(activityID) {
            let shown = activity.presentation
            // One first-person account of what happened. A record without
            // execution evidence keeps its own narrated paragraph.
            let paragraph = activity.paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            let account = activity.work == nil ? (paragraph.isEmpty ? activity.summary : paragraph)
                : (shown.paragraph.isEmpty ? shown.summary : shown.paragraph)
            let subtitle = Self.subtitleLine(shown: shown, account: account)
            let steps = activity.steps
            let steeringRevisions = activity.work?.steeringRevisions ?? []
            let planItems = activity.work?.detailPlan ?? []
            let planLive = activity.work?.phase.open == true
            // A recorded step carries its own finding on its own row, so the
            // separate finding notes are only for records without steps.
            let findings = steps.contains { $0.headline != nil } ? []
                : Self.detailFindings(shown: shown, account: account, isLive: activity.showsActivityMotion)
            // Everything the work did is one MAIN timeline (C12): every step in
            // recorded order with its exact status, the files a step delivered
            // attached to that step, the live plan and the findings, each row
            // opening its own detail where it has one.
            let items = Self.mainItems(steps: steps, work: activity.work, expanded: expandedGroups,
                                       plan: planItems, findings: findings,
                                       deliverables: shown.deliverables)
            let filesByStep = Self.deliveredFiles(shown.deliverables, steps: steps)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ActivityDetailHeader(title: shown.title, result: subtitle,
                                         time: Self.timeStamp(for: activity))
                    if let latest = steeringRevisions.last {
                        steeringBanner(latest)
                            .padding(.top, 12)
                    }
                    detailDivider.padding(.top, ActivityMetrics.timeToDivider)
                    ActivityDetailParagraph(text: account)
                    if !items.isEmpty {
                        detailDivider
                        ActivityMainHeading()
                    }
                    ForEach(Array(items.enumerated()), id: \.element.id) { position, item in
                        let isLast = position == items.count - 1
                        switch item {
                        case .step(let index, let step):
                            stepRow(step, index: index, activity: activity.id,
                                    files: filesByStep[step.id] ?? [], isLast: isLast)
                        case .group(let group):
                            groupRow(group, isLast: isLast)
                        case .deliverable(let index, let deliverable):
                            deliverableRow(deliverable, index: index, isLast: isLast)
                        case .plan(let index, let planItem):
                            planRow(planItem, index: index, live: planLive, isLast: isLast)
                        case .finding(let index, let finding):
                            findingRow(finding, index: index, isLast: isLast)
                        }
                    }
                    if let command = activity.command {
                        // The literal command a request asked to run: kept,
                        // but behind a quiet disclosure, never the content.
                        ActivityTechnicalDisclosure(entries: [.init(label: "Command", value: command)])
                            .padding(.top, items.isEmpty ? 14 : 4)
                    }
                    let delegated = chat.delegation.tasks(in: activity.id)
                    if !delegated.isEmpty {
                        DelegationRows(tasks: delegated).padding(.top, 18)
                    }
                    if let work = activity.work, let report = work.completionReport, !report.isEmpty {
                        CompletionNotice(kind: work.completionKind, report: report)
                            .padding(.top, 18)
                    }
                    // One live locus (B6): when a step already carries
                    // the current state, no second "Working" row runs
                    // underneath the timeline.
                    if activity.showsActivityMotion, !activity.steps.contains(where: { $0.state == .current }) {
                        HStack(spacing: 8) {
                            WorkingDots(color: .secondary, size: 18)
                            Text(activity.liveLabel ?? "Working")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 14)
                    }
                    if let summaries = activity.work?.dependentSummaries, !summaries.isEmpty {
                        ForEach(Array(summaries.enumerated()), id: \.offset) { _, summary in
                            Text(summary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 26)
            }
            .onAppear { ActivityNarrationRuntime.engine(for: presence)?.visibleRecord = activityID }
            .onDisappear {
                if let engine = ActivityNarrationRuntime.engine(for: presence), engine.visibleRecord == activityID {
                    engine.visibleRecord = nil
                }
            }
        } else {
            Text("This entry was cleared.")
                .foregroundStyle(.secondary)
                .padding(22)
        }
    }

    // MARK: Status-check groups

    /// A run of consecutive status checks of background work, collapsed
    /// into one row of the one MAIN timeline.
    struct StatusGroup: Equatable, Identifiable {
        var id: UUID { members[0].step.id }
        var members: [(index: Int, step: ProfileStep)]
        var background: Bool

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.members.map(\.step) == rhs.members.map(\.step) }

        var title: String { "\(members.count) \(background ? "background status checks" : "status checks")" }
        var failed: Int { members.filter { $0.step.state == .failed }.count }
        var unconfirmed: Int { members.filter { $0.step.state == .pending }.count }
        var running: Int { members.filter { $0.step.state == .current }.count }
        var confirmed: Int { members.filter { $0.step.state == .done }.count }

        /// The group's own state: a failure inside surfaces on the group,
        /// then an unconfirmed or running check, then all confirmed.
        var state: ProfileStep.StepState {
            if failed > 0 { return .failed }
            if running > 0 { return .current }
            if unconfirmed > 0 { return .pending }
            return .done
        }

        var detail: String {
            var parts: [String] = []
            if failed > 0 { parts.append("\(failed) failed") }
            if unconfirmed > 0 { parts.append("\(unconfirmed) unconfirmed") }
            if running > 0 { parts.append("\(running) running") }
            if parts.isEmpty { return "All confirmed" }
            if confirmed > 0 { parts.append("\(confirmed) confirmed") }
            return parts.joined(separator: ", ")
        }
    }

    enum TimelineRow: Identifiable {
        case step(index: Int, step: ProfileStep)
        case group(StatusGroup)

        var id: String {
            switch self {
            case .step(_, let step): step.id.uuidString
            case .group(let group): "group-" + group.id.uuidString
            }
        }
    }

    /// The fewest consecutive status checks that collapse into one row.
    static let statusGroupMinimum = 3

    /// The timeline's rows. A run of at least `statusGroupMinimum`
    /// consecutive status checks (inspection operations: polling a
    /// background task, reading its output, waiting on it, looking at a
    /// log) becomes one group row; a failed, unconfirmed or running check
    /// inside it is never hidden and stays a row of its own beneath the
    /// group. Opened, the group lists every check. Every other step, and
    /// every note, keeps its place; a note ends a run.
    static func timelineRows(steps: [ProfileStep], work: ActivityWork?, expanded: Set<UUID> = []) -> [TimelineRow] {
        func isCheck(_ step: ProfileStep) -> Bool {
            guard step.isNote != true, let work else { return false }
            return work.calls.first(where: { $0.row == step.id })?.inspection == true
        }
        func isBackground(_ step: ProfileStep) -> Bool {
            work?.calls.first(where: { $0.row == step.id })?.title.contains("background task") == true
        }
        var rows: [TimelineRow] = []
        var index = 0
        while index < steps.count {
            guard isCheck(steps[index]) else {
                rows.append(.step(index: index, step: steps[index]))
                index += 1
                continue
            }
            var end = index
            while end < steps.count, isCheck(steps[end]) { end += 1 }
            let run = (index..<end).map { (index: $0, step: steps[$0]) }
            if run.count >= statusGroupMinimum {
                let group = StatusGroup(members: run, background: run.allSatisfy { isBackground($0.step) })
                rows.append(.group(group))
                let open = expanded.contains(group.id)
                for member in run where open || member.step.state != .done {
                    rows.append(.step(index: member.index, step: member.step))
                }
            } else {
                for member in run { rows.append(.step(index: member.index, step: member.step)) }
            }
            index = end
        }
        return rows
    }

    // MARK: The one MAIN timeline

    /// One row of MAIN. Steps and status groups come from `timelineRows`;
    /// a delivered file whose step is not in the record, the live plan and
    /// the findings join the same column after them (C12: no parallel
    /// FINDINGS, DELIVERABLES or PLAN sections).
    enum MainItem: Identifiable {
        case step(index: Int, step: ProfileStep)
        case group(StatusGroup)
        case deliverable(index: Int, ActivityPresentation.Deliverable)
        case plan(index: Int, ActivityWork.PlanItem)
        case finding(index: Int, SemanticActivity.Highlight)

        var id: String {
            switch self {
            case .step(_, let step): step.id.uuidString
            case .group(let group): "group-" + group.id.uuidString
            case .deliverable(let index, let item): "file-\(index)-\(item.name)"
            case .plan(let index, _): "plan-\(index)"
            case .finding(let index, _): "finding-\(index)"
            }
        }
    }

    /// MAIN, in order: the recorded steps (with their status groups), then
    /// delivered files that no recorded step produced, then the live plan,
    /// then the findings. A file a step produced is attached to that step
    /// (`deliveredFiles`) instead of getting a row of its own.
    static func mainItems(steps: [ProfileStep], work: ActivityWork?, expanded: Set<UUID> = [],
                          plan: [ActivityWork.PlanItem] = [],
                          findings: [SemanticActivity.Highlight] = [],
                          deliverables: [ActivityPresentation.Deliverable] = []) -> [MainItem] {
        var items: [MainItem] = timelineRows(steps: steps, work: work, expanded: expanded).map { row in
            switch row {
            case .step(let index, let step): .step(index: index, step: step)
            case .group(let group): .group(group)
            }
        }
        let stepIDs = Set(steps.filter { $0.isNote != true }.map(\.id))
        for (index, item) in deliverables.enumerated() where item.stepID.map({ !stepIDs.contains($0) }) ?? true {
            items.append(.deliverable(index: index, item))
        }
        items += plan.enumerated().map { .plan(index: $0.offset, $0.element) }
        items += findings.enumerated().map { .finding(index: $0.offset, $0.element) }
        return items
    }

    /// The files each recorded step delivered, by step id, in delivery order.
    static func deliveredFiles(_ deliverables: [ActivityPresentation.Deliverable],
                               steps: [ProfileStep]) -> [UUID: [String]] {
        let stepIDs = Set(steps.filter { $0.isNote != true }.map(\.id))
        var files: [UUID: [String]] = [:]
        for item in deliverables {
            guard let id = item.stepID, stepIDs.contains(id) else { continue }
            files[id, default: []].append(item.name)
        }
        return files
    }

    static func ringState(_ state: ProfileStep.StepState) -> ActivityRingState {
        switch state {
        case .done: .done
        case .failed: .failed
        case .current: .running
        case .pending: .pending
        }
    }

    /// A plan item's ring. The plan is intent: a done item wears the quiet
    /// planned check, never the green confirmed ring.
    static func planRingState(_ status: String, live: Bool = true) -> ActivityRingState {
        switch status.lowercased() {
        case "completed", "done": .planned
        case "in_progress" where live: .running
        default: .pending
        }
    }

    static func planStatusText(_ status: String, live: Bool = true) -> String {
        switch status.lowercased() {
        case "completed", "done": "Ticked off"
        case "cancelled": "Not done"
        case "in_progress" where live: "In progress"
        default: live ? "To do" : "Not finished"
        }
    }

    @ViewBuilder private func groupRow(_ group: StatusGroup, isLast: Bool) -> some View {
        let open = expandedGroups.contains(group.id)
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                if open { expandedGroups.remove(group.id) } else { expandedGroups.insert(group.id) }
            }
        } label: {
            ActivityTimelineRow(isLast: isLast) {
                ActivityStepRing(state: Self.ringState(group.state))
            } content: {
                ActivityStepLabel(title: group.title, detail: group.detail,
                                  detailIsFailure: group.failed > 0, chevronAngle: open ? 90 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(open ? "Expanded" : "Collapsed"). \(group.detail)")
        .accessibilityHint(open ? "Hides the individual checks" : "Shows the individual checks")
        .accessibilityIdentifier("activity.detail.group.\(group.members[0].index)")
    }

    /// A confirmed delivered file whose producing step is not in the record.
    private func deliverableRow(_ item: ActivityPresentation.Deliverable, index: Int, isLast: Bool) -> some View {
        ActivityTimelineRow(isLast: isLast) {
            ActivityStepRing(state: item.confirmed ? .done : .pending)
        } content: {
            ActivityStepLabel(title: item.name, detail: item.confirmed ? "Delivered file" : "File not confirmed",
                              showsChevron: false)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("activity.detail.deliverable.\(index)")
    }

    private func planRow(_ item: ActivityWork.PlanItem, index: Int, live: Bool, isLast: Bool) -> some View {
        ActivityTimelineRow(isLast: isLast) {
            ActivityStepRing(state: Self.planRingState(item.status, live: live))
        } content: {
            ActivityStepLabel(title: item.content, detail: Self.planStatusText(item.status, live: live),
                              showsChevron: false, strikethrough: item.status == "cancelled")
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Self.planStatusText(item.status, live: live))
        .accessibilityIdentifier("activity.detail.plan.\(index)")
    }

    /// A finding of the settled work, as a note on the same rail: a small
    /// dot in the colour of its basis, never a ring that claims a step.
    private func findingRow(_ item: SemanticActivity.Highlight, index: Int, isLast: Bool) -> some View {
        ActivityTimelineRow(isLast: isLast) {
            Circle()
                .fill(findingDotTone(item.basis))
                .frame(width: 6, height: 6)
        } content: {
            Text(item.text)
                .font(ActivityStyle.Fonts.stepCopy)
                .foregroundStyle(ActivityStyle.secondary)
                .lineHeight(.multiple(factor: ActivityStyle.stepDetailPitch))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("activity.detail.finding.\(index)")
    }

    private func findingDotTone(_ basis: SemanticActivity.Basis) -> AnyShapeStyle {
        switch basis {
        case .failed: AnyShapeStyle(ActivityStyle.ringFailure)
        case .confirmed: AnyShapeStyle(ActivityStyle.ringSuccess)
        case .reported: AnyShapeStyle(ActivityStyle.secondary)
        case .intended: AnyShapeStyle(ActivityStyle.ringRunning)
        }
    }

    /// The line under the title: the short outcome, unless it says
    /// nothing the paragraph below does not already say.
    static func subtitleLine(shown: ActivityPresentation, account: String) -> String? {
        let line = shown.visibleResult.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.caseInsensitiveCompare(shown.title) != .orderedSame,
              !repeatsOutcome(line, in: account) else { return nil }
        return line
    }

    /// Keep the short outcome in the history row, but avoid echoing it
    /// above the detail account. Compare whole statements, not loose word
    /// overlap: a distinct failure, qualifier or number must stay visible.
    static func repeatsOutcome(_ subtitle: String, in account: String) -> Bool {
        func words(_ text: String) -> [String] {
            var tokens = SemanticValidator.tokens(text)
            if tokens.first == "i" { tokens.removeFirst() }
            return tokens
        }
        let target = words(subtitle)
        guard !target.isEmpty else { return false }
        if words(account) == target { return true }
        return account.split(whereSeparator: { ".!?\n".contains($0) }).contains { words(String($0)) == target }
    }

    /// Keep the bare time for today and history rows; distinguish
    /// yesterday from older calendar dates in details.
    static func timeStamp(for activity: ProfileActivity, includeDay: Bool = true,
                          now: Date = Date(), calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "h:mma"
        let time = formatter.string(from: activity.date).lowercased()
        if !includeDay || calendar.isDate(activity.date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(activity.date, inSameDayAs: yesterday) {
            return "Yesterday at \(time)"
        }
        formatter.dateFormat = "d MMM, h:mma"
        return formatter.string(from: activity.date).lowercased()
    }

    // One compact badge retains the approved toolbar geometry. The actual
    // outcome and any unconfirmed/failed step remain visible independently.
    static func badgeLabel(_ activity: ProfileActivity) -> String? {
        if activity.work?.phase == .paused { return "Paused" }
        return activity.outcome ?? (activity.complete ? "Complete" : nil)
    }

    static func completionQualifier(_ activity: ProfileActivity) -> String? {
        guard activity.complete, badgeLabel(activity) == "Complete" else { return nil }
        let qualifiers = [activity.stepQualifier, activity.dependentAttention].compactMap { $0 }
        return qualifiers.isEmpty ? nil : qualifiers.joined(separator: " · ")
    }

    static func badgeTint(_ activity: ProfileActivity) -> Color {
        switch badgeLabel(activity) {
        case "Paused": return .orange
        case "Complete": return completionQualifier(activity) == nil ? .green : ProfileActivity.amber
        default: return activity.detailStatusColor
        }
    }

    @ViewBuilder static func outcomeBadge(_ activity: ProfileActivity) -> some View {
        if let reported = ActivityBadgeCopy.reportedOutcome(for: activity) {
            // The turn ended normally but the agent said the work did not.
            ProfileDetailBadge(label: reported, tint: reported == "Failed" ? .red : ProfileActivity.amber,
                               identifier: "activity.outcome")
        } else if let badge = badgeLabel(activity) {
            let tint = badgeTint(activity)
            let qualifier = ActivityBadgeCopy.qualifier(for: activity)
            if let qualifier {
                // C13: a completion with failed or unresolved work is never a
                // bare "Complete"; the qualifier is visible in the badge.
                ActivityQualifiedBadge(label: badge, qualifier: qualifier, tint: tint,
                                       labelValue: completionQualifier(activity))
            } else {
                ProfileDetailBadge(label: badge, tint: tint, identifier: "activity.outcome")
                    .accessibilityValue(completionQualifier(activity) ?? "")
            }
        }
    }

    @ViewBuilder private func stepRow(_ step: ProfileStep, index: Int, activity: UUID,
                                      files: [String] = [], isLast: Bool) -> some View {
        if step.isNote == true {
            ActivityTimelineRow(isLast: isLast) {
                Circle().fill(ActivityStyle.secondary).frame(width: 6, height: 6)
            } content: {
                Text(step.title)
                    .font(ActivityStyle.Fonts.stepCopy)
                    .foregroundStyle(ActivityStyle.secondary)
                    .lineHeight(.multiple(factor: ActivityStyle.stepDetailPitch))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            NavigationLink(value: StepRoute(activity: activity, step: step.id)) {
                ActivityTimelineRow(isLast: isLast) {
                    ActivityStepRing(state: Self.ringState(step.state))
                } content: {
                    ActivityStepLabel(title: step.headline ?? step.title, detail: Self.rowFinding(step), files: files)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Self.stepAccessibilityValue(step.state))
            .accessibilityIdentifier("activity.detail.step.\(index)")
        }
    }

    private static func stepAccessibilityValue(_ state: ProfileStep.StepState) -> String {
        switch state {
        case .done: "Complete"
        case .failed: "Failed"
        case .current: "In progress"
        case .pending: "Unconfirmed"
        }
    }

    /// The one line under a step: what it found, or nothing when the record
    /// shows no finding. Steps saved before findings existed keep their detail.
    static func rowFinding(_ step: ProfileStep) -> String? {
        guard step.headline != nil else { return timelineDetail(step) }
        return step.finding?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    static func timelineDetail(_ step: ProfileStep) -> String? {
        let detail = step.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !detail.isEmpty else { return nil }
        if step.state == .done {
            if detail.caseInsensitiveCompare(step.title) == .orderedSame { return nil }
            if ["Command completed", "Operation completed", "Read completed", "Search completed"].contains(detail) {
                return nil // The green ring already communicates a confirmed generic completion.
            }
        }
        return detail
    }

    static func detailFindings(shown: ActivityPresentation, account: String, isLive: Bool) -> [SemanticActivity.Highlight] {
        guard !isLive else { return [] }
        let normalizedAccount = account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let eligible = shown.highlights.filter { item in
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return false }
            if text.lowercased() == normalizedAccount { return false }
            return shown.generation == .generated || item.basis == .failed
        }
        return Array(eligible.prefix(4))
    }

    private func steeringBanner(_ revision: ActivityWork.SteeringRevision) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text("Direction updated")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            Text(revision.instruction)
                .font(.footnote)
                .foregroundStyle(.primary)
            if !revision.previousObjective.isEmpty,
               revision.previousObjective.caseInsensitiveCompare(revision.instruction) != .orderedSame {
                Text("Earlier: \(revision.previousObjective)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("activity.steering.banner")
    }

    private var detailDivider: some View {
        Rectangle()
            .fill(Color.contrastOverlay)
            .frame(height: 1)
            .padding(.horizontal, -20)
            .accessibilityHidden(true)
    }
}

/// MERGE POINT for the badge copy (C13). The visible outcome badge reads
/// "Complete · <qualifier>" when a completed turn has failed or unresolved
/// steps or delegated/background children, so the state is never carried by
/// the amber tint alone. The qualifier names what failed from the record
/// (`ProfileActivity` step counts and `ActivityWork` child states).
enum ActivityBadgeCopy {
    /// The short qualifier the badge shows after its outcome word, or nil for
    /// a clean completion, a running turn or a host outcome ("Failed",
    /// "Stopped"), which already says how it ended. At most two facts, most
    /// severe first, so the badge stays one line beside the close button.
    static func qualifier(for activity: ProfileActivity) -> String? {
        guard ActivityDetail.completionQualifier(activity) != nil else { return nil }
        return facts(for: activity).prefix(2).joined(separator: ", ").nilIfEmpty
            ?? ActivityDetail.completionQualifier(activity)
    }

    /// The agent's own verdict when it is worse than the host's "Complete":
    /// a turn that ended normally can still have failed at its goal.
    static func reportedOutcome(for activity: ProfileActivity) -> String? {
        guard ActivityDetail.badgeLabel(activity) == "Complete" else { return nil }
        switch activity.work?.agentOutcome {
        case "failed": return "Failed"
        case "partial": return "Partly done"
        default: return nil
        }
    }

    static func facts(for activity: ProfileActivity) -> [String] {
        func count(_ n: Int, _ noun: String, _ status: String) -> String? {
            n > 0 ? "\(n) \(noun)\(n == 1 ? "" : "s") \(status)" : nil
        }
        let children = activity.work.map { Array($0.children.values) } ?? []
        let processes = activity.work.map { Array($0.processes.values) } ?? []
        let failedTasks = children.filter { $0 == .failed || $0 == .timedOut }.count
            + processes.filter { $0 == .failed }.count
        let stoppedTasks = children.filter { $0 == .interrupted }.count + processes.filter { $0 == .interrupted }.count
        let unknownTasks = children.filter { $0 == .unknown }.count + processes.filter { $0 == .unknown }.count
        let pendingTasks = children.filter { $0 == .requested || $0 == .running || $0 == .paused }.count
            + processes.filter { $0 == .launched || $0 == .running }.count
        return [
            count(activity.failedStepCount, "step", "failed"),
            count(failedTasks, "task", "failed"),
            count(stoppedTasks, "task", "stopped"),
            count(activity.unconfirmedStepCount, "step", "unconfirmed"),
            count(unknownTasks, "task", "unconfirmed"),
            count(pendingTasks, "task", "pending")
        ].compactMap { $0 }
    }
}

fileprivate extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// An open request from the host, answerable from the profile.
/// Approvals get the Decline / Allow pair; questions and
/// credentials get the same card the chat shows.
struct PermissionDetail: View {
    let messageID: UUID
    var onSettled: () -> Void
    @EnvironmentObject private var presence: PresenceStore
    @EnvironmentObject private var chat: HermesChat

    var body: some View {
        ScrollView {
            if let open = presence.openRequests.first(where: { $0.messageID == messageID }) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        ServiceIcon(target: open.request.permissionTarget, symbol: RequestCard.symbol(for: open.request))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(RequestCard.title(for: open.request)).font(.title3.weight(.bold))
                            if let label = open.request.permissionTarget?.label { Text(label).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .padding(.top, 10)
                    Text(open.text)
                        .font(.body)
                        .padding(.top, 8)
                    Text("Waiting")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 6)
                    if let command = open.request.command {
                        Text("DETAILS")
                            .font(.subheadline.weight(.semibold))
                            .tracking(1)
                            .padding(.top, 22)
                            .padding(.bottom, 8)
                        Text(command)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    if open.request.kind == .approval {
                        let layout = open.request.choices.count <= 2
                            ? AnyLayout(HStackLayout(spacing: 12))
                            : AnyLayout(VStackLayout(spacing: 12))
                        layout {
                            ForEach(open.request.choices, id: \.self) { choice in
                                Button {
                                    haptic()
                                    chat.answer(request: open.request, messageID: open.messageID, choice: choice)
                                } label: {
                                    Text(PendingRequest.approvalLabel(choice))
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(choice == "deny" ? Color.primary : Color.white)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 50)
                                        .background(choice == "deny" ? Color.surface : Color.blue, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("profile.permission.choice.\(choice)")
                            }
                        }
                        .disabled(chat.answeringMessages.contains(open.messageID))
                        .opacity(chat.answeringMessages.contains(open.messageID) ? 0.45 : 1)
                        .padding(.top, 26)
                        if chat.answeringMessages.contains(open.messageID) {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Sending your answer…").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.top, 10)
                            .accessibilityElement(children: .combine)
                        } else if open.request.sendFailed {
                            Text("Answer not confirmed. Check the request before trying again.")
                                .font(.caption).foregroundStyle(.red)
                                .padding(.top, 10)
                        }
                    } else {
                        RequestCard(messageID: open.messageID, text: open.text, request: open.request)
                            .padding(.top, 22)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 26)
            } else {
                Text("No longer waiting.")
                    .foregroundStyle(.secondary)
                    .padding(22)
                    .task {
                        do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                        guard !Task.isCancelled else { return }
                        onSettled()
                    }
            }
        }
    }
}

/// A settled request, as the history records it.
struct HistoryDetail: View {
    let activityID: UUID
    @EnvironmentObject private var presence: PresenceStore

    var body: some View {
        ScrollView {
            if let entry = presence.requestHistoryEntry(activityID) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 12) {
                        ServiceIcon(target: entry.permissionTarget, symbol: entry.kind.symbol)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.title).font(.title3.weight(.bold))
                            if let label = entry.permissionTarget?.label { Text(label).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .padding(.top, 10)
                    Text(entry.summary)
                        .font(.body)
                        .padding(.top, 8)
                    Text(ProfileView.rowTime(for: entry))
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 6)
                    Text("DETAILS")
                        .font(.subheadline.weight(.semibold))
                        .tracking(1)
                        .padding(.top, 22)
                        .padding(.bottom, 8)
                    field("Outcome", PermissionDecisionPresentation(
                        outcome: entry.requestAwaitingReconciliation == true ? nil : entry.outcome).label)
                    field("When", entry.date.formatted(date: .abbreviated, time: .shortened))
                    if let command = entry.command { field("Command", command) }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 26)
            }
        }
    }

    private func field(_ name: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(name)
                .font(.body.weight(.semibold))
                .frame(width: 130, alignment: .leading)
            Text(value)
                .font(.body)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
    }
}

struct JobDetail: View {
    let jobID: String
    var onEditInChat: (String) -> Void
    @EnvironmentObject private var cronStore: CronJobsStore
    @EnvironmentObject private var connection: HermesConnection
    @EnvironmentObject private var presence: PresenceStore
    @Environment(\.dismiss) private var dismiss
    @State private var runs: [(when: String, what: String)] = []
    @State private var note: String?
    @State private var openedScope: ProfileView.IdentityScope?

    private var currentScope: ProfileView.IdentityScope { .init(connection) }
    private var job: ScheduledJob? {
        guard openedScope == nil || openedScope == currentScope else { return nil }
        return cronStore.visibleJobs(in: currentScope).first { $0.id == jobID }
    }
    private var canMutate: Bool {
        currentScope.permitsWrite(loaded: cronStore.scope, opened: openedScope)
            && job?.isReal == true && !cronStore.pendingJobs.contains(jobID)
    }

    var body: some View {
        ScrollView {
            if let job {
                VStack(alignment: .leading, spacing: 0) {
                    Text(job.name)
                        .font(.title3.weight(.bold))
                        .padding(.top, 12)
                    Text(job.cadence)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .padding(.top, 3)

                    HStack {
                        Text("Enabled").font(.body)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { job.enabled },
                            set: { newValue in
                                guard canMutate, let openedScope else { return }
                                Task {
                                    if await cronStore.setEnabled(job, newValue, expected: openedScope) {
                                        presence.log(.schedule, title: job.name, summary: newValue ? "Resumed" : "Paused")
                                    } else {
                                        note = "Hermes didn't accept that change."
                                    }
                                }
                            }))
                            .labelsHidden()
                            .tint(.blue)
                            .disabled(!canMutate)
                    }
                    .padding(.horizontal, 18)
                    .frame(height: 62)
                    .background(Color.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.top, 20)

                    if !runs.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Recent runs")
                                .font(.body.weight(.semibold))
                                .padding(.bottom, 6)
                            ForEach(Array(runs.enumerated()), id: \.offset) { index, run in
                                HStack {
                                    Text(run.when).font(.body)
                                    Spacer()
                                    Text(run.what).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 9)
                                if index < runs.count - 1 { Divider() }
                            }
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(Color.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding(.top, 14)
                    }

                    NavigationLink {
                        RoutineRunHistoryView(jobID: job.id)
                    } label: {
                        HStack {
                            Text("Run history").font(.body)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 18)
                        .frame(minHeight: 52)
                        .background(Color.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 14)
                    .accessibilityHint("Shows last and next runs, outcomes and delivery.")

                    if job.permits(.edit).isAllowed {
                        NavigationLink {
                            RoutineEditorView(mode: .edit(job.id)) {}
                        } label: {
                            Text("Edit routine")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 52)
                                .background(Color.blue, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canMutate)
                        .padding(.top, 22)
                    } else if job.isReal, case .refused(let reason) = job.permits(.edit) {
                        Text(reason)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, 18)
                    }

                    Button {
                        haptic()
                        guard openedScope == currentScope else { return }
                        onEditInChat("About my scheduled job “\(job.name)” (\(job.cadence)): ")
                    } label: {
                        Text("Edit in chat")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Color.surface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                    Button {
                        haptic()
                        Task {
                            guard canMutate, let openedScope else { return }
                            let outcome = await cronStore.trigger(job, expected: openedScope)
                            guard outcome != .stale else { return }
                            note = outcome.message
                            if outcome.isAccepted {
                                // A trigger is a claim on the scheduler, not a finished run.
                                presence.log(.schedule, title: job.name, summary: "Run requested from iPhone", outcome: "Requested")
                                await loadRuns(job)
                            }
                        }
                    } label: {
                        Text("Run now")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Color.surface, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canMutate)
                    .padding(.top, 10)
                    Button {
                        haptic()
                        Task {
                            guard canMutate, let openedScope else { return }
                            if await cronStore.delete(job, expected: openedScope) {
                                presence.log(.schedule, title: job.name, summary: "Deleted from iPhone", outcome: "Done")
                                dismiss()
                            } else {
                                note = "Hermes didn't delete it."
                            }
                        }
                    } label: {
                        Text("Delete")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canMutate)
                    .padding(.top, 6)
                    if let note {
                        Text(note)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 6)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 26)
                .task(id: currentScope) {
                    if openedScope == nil { openedScope = currentScope }
                    await loadRuns(job)
                }
            } else {
                Text("This job is no longer available in the opened profile.")
                    .foregroundStyle(.secondary)
                    .padding(22)
            }
        }
        .onAppear { if openedScope == nil { openedScope = currentScope } }
        .onChange(of: currentScope) { _, _ in runs = []; note = nil }
    }

    private func loadRuns(_ job: ScheduledJob) async {
        guard job.isReal, let openedScope,
              currentScope.permitsWrite(loaded: cronStore.scope, opened: openedScope),
              let history = await cronStore.runHistory(job, expected: openedScope, limit: 20),
              !Task.isCancelled,
              currentScope.permitsWrite(loaded: cronStore.scope, opened: openedScope) else { return }
        // Script rows carry their ledger verdict too, so they no longer read
        // as unconfirmed when the scheduler recorded an outcome.
        runs = history.runs.prefix(8).compactMap { run in
            guard run.startedAt != nil || run.endedAt != nil else { return nil }
            let what = [run.status.label, run.delivery?.label].compactMap { $0 }.joined(separator: ", ")
            return (RoutineRunRow.whenText(run), what)
        }
    }
}
