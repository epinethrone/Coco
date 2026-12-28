// MARK: - Personal goals

import SwiftUI
import CryptoKit

enum GoalKind: String, Codable, CaseIterable, Identifiable {
    case objective, tracking
    var id: String { rawValue }
    var label: String { self == .objective ? "Goal" : "Tracking" }
}

enum GoalStatus: String, Codable, CaseIterable, Identifiable {
    case active, paused, retired, completed
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
}

enum GoalMomentum: String, Codable, CaseIterable, Identifiable {
    case onTrack, atRisk, behind
    var id: String { rawValue }
    var label: String {
        switch self {
        case .onTrack: return "On track"
        case .atRisk: return "At risk"
        case .behind: return "Behind"
        }
    }
}

struct GoalMilestone: Codable, Equatable, Identifiable {
    var id = UUID()
    let title: String
    var completed = false
}

struct GoalProgress: Codable, Equatable, Identifiable {
    var id = UUID()
    var date = Date()
    let text: String
}

/// A user-owned plan, not an autonomous Hermes session goal.
/// A chat turn or a checked milestone cannot settle the whole plan.
struct GoalItem: Codable, Equatable, Identifiable {
    var id = UUID()
    var title: String
    var detail: String
    var kind: GoalKind
    var category: String
    var status: GoalStatus = .active
    var momentum: GoalMomentum? = nil
    var milestones: [GoalMilestone] = []
    var history: [GoalProgress] = []
    var createdAt = Date()

    static let categories = ["Health", "Relationships", "Finance", "Career", "Interests", "Productivity", "Something else"]
    // Preserve prior saved goals, including their original category labels.
    private static let legacyCategories = ["Personal growth", "Learning", "Work", "Creative projects", "Everyday life", "Other"]
    static func validCategory(_ category: String) -> Bool {
        categories.contains(category) || legacyCategories.contains(category)
    }
    static func categoryIcon(_ category: String) -> String {
        switch category {
        case "Health": return "heart"
        case "Relationships": return "person.2"
        case "Finance": return "dollarsign"
        case "Career": return "building.2"
        case "Interests": return "paintpalette"
        case "Productivity": return "laptopcomputer"
        default: return "target"
        }
    }
    static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func valid(_ text: String, limit: Int) -> Bool {
        !clean(text).isEmpty && text.utf8.count <= limit
    }

    func validate() throws {
        guard Self.valid(title, limit: 240), Self.valid(detail, limit: 6000),
              Self.validCategory(category), milestones.count <= 30, history.count <= 200,
              Set(milestones.map(\.id)).count == milestones.count,
              Set(history.map(\.id)).count == history.count,
              milestones.allSatisfy({ Self.valid($0.title, limit: 480) }),
              history.allSatisfy({ Self.valid($0.text, limit: 3000) }) else {
            throw GoalStorageError.invalid
        }
    }

    mutating func record(_ text: String) throws {
        guard Self.valid(text, limit: 3000), history.count < 200 else { throw GoalStorageError.invalid }
        history.append(GoalProgress(text: Self.clean(text)))
    }

    mutating func changeStatus(_ next: GoalStatus) throws {
        guard next != status else { return }
        try record(next == .active && status == .completed ? "Reopened" : "Marked \(next.label.lowercased())")
        status = next
    }

    mutating func toggleMilestone(_ id: UUID) throws {
        guard let i = milestones.firstIndex(where: { $0.id == id }) else { throw GoalStorageError.invalid }
        let done = !milestones[i].completed
        try record("\(done ? "Completed" : "Reopened") milestone: \(milestones[i].title)")
        milestones[i].completed = done
    }
}

enum GoalStorageError: Error { case invalid, tooLarge, stale }

struct GoalSnapshot: Codable, Equatable {
    var version = 1
    let owner: FeedOwner
    var items: [GoalItem] = []

    func validate(for owner: FeedOwner) throws {
        guard version == 1, self.owner == owner, items.count <= 150,
              Set(items.map(\.id)).count == items.count else { throw GoalStorageError.invalid }
        for item in items { try item.validate() }
    }

    mutating func insert(_ item: GoalItem) throws {
        guard items.count < 150, !items.contains(where: { $0.id == item.id }) else { throw GoalStorageError.invalid }
        try item.validate()
        items.insert(item, at: 0)
    }

    mutating func update(_ expected: GoalItem, _ action: (inout GoalItem) throws -> Void) throws {
        guard let i = items.firstIndex(where: { $0.id == expected.id }), items[i] == expected else {
            throw GoalStorageError.stale
        }
        var candidate = items[i]
        try action(&candidate)
        guard candidate.id == expected.id, candidate.createdAt == expected.createdAt else { throw GoalStorageError.invalid }
        try candidate.validate()
        items[i] = candidate
    }

    mutating func delete(_ expected: GoalItem) throws {
        guard let i = items.firstIndex(where: { $0.id == expected.id }), items[i] == expected else {
            throw GoalStorageError.stale
        }
        items.remove(at: i)
    }
}

struct GoalDisk {
    static let maximumBytes = 2 * 1024 * 1024
    static let shared = GoalDisk(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("coco-goals-v1", isDirectory: true))
    let directory: URL

    private func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func serverDirectory(_ address: String) -> URL {
        directory.appendingPathComponent(digest(address), isDirectory: true)
    }

    func file(for owner: FeedOwner) -> URL {
        serverDirectory(owner.account.address).appendingPathComponent(digest(owner.namespace) + ".json")
    }

    func load(_ owner: FeedOwner) throws -> GoalSnapshot {
        let url = file(for: owner)
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumBytes else {
                throw GoalStorageError.tooLarge
            }
            data = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return GoalSnapshot(owner: owner)
        }
        guard data.count <= Self.maximumBytes else { throw GoalStorageError.tooLarge }
        let snapshot = try JSONDecoder().decode(GoalSnapshot.self, from: data)
        try snapshot.validate(for: owner)
        return snapshot
    }

    func save(_ snapshot: GoalSnapshot, for owner: FeedOwner) throws {
        try snapshot.validate(for: owner)
        let data = try JSONEncoder().encode(snapshot)
        guard data.count <= Self.maximumBytes else { throw GoalStorageError.tooLarge }
        try FileManager.default.createDirectory(at: serverDirectory(owner.account.address), withIntermediateDirectories: true)
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        try data.write(to: file(for: owner), options: [.atomic, .completeFileProtection])
    }

    func profileLifecycleBlocker(server: StoredHermesServer, profile: String) -> String? {
        var record = server
        record.profile = profile
        guard let owner = FeedOwner(record) else { return "Goals ownership could not be verified." }
        do {
            return try load(owner).items.isEmpty ? nil :
                "This profile has local goals. Review and remove them before renaming or deleting the profile."
        } catch { return "Local goals could not be inspected safely." }
    }

    func removeServer(_ address: String) throws {
        do { try FileManager.default.removeItem(at: serverDirectory(address)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {}
    }
}

@MainActor final class GoalStore: ObservableObject {
    enum Status: Equatable { case disconnected, unidentified, ready, failed }
    private let disk: GoalDisk
    @Published private(set) var scope: CocoSettingsScope?
    @Published private(set) var status: Status = .disconnected
    @Published private(set) var snapshot: GoalSnapshot?
    @Published private(set) var writeFailed = false

    init(disk: GoalDisk = .shared) { self.disk = disk }

    func activate(_ target: CocoSettingsScope?) {
        scope = target
        snapshot = nil
        writeFailed = false
        guard let target else { status = .disconnected; return }
        guard let owner = FeedOwner(target.server), owner.profile == target.profile else {
            status = .unidentified
            return
        }
        do {
            snapshot = try disk.load(owner)
            status = .ready
        } catch { status = .failed }
    }

    func visible(_ current: CocoSettingsScope?) -> GoalSnapshot? {
        guard let current, current == scope, status == .ready else { return nil }
        return snapshot
    }

    @discardableResult
    func mutate(_ target: CocoSettingsScope, connection: HermesConnection,
                change: (inout GoalSnapshot) throws -> Void) -> Bool {
        guard target.isCurrent(connection), let previous = visible(target) else { return false }
        do {
            var next = try disk.load(previous.owner)
            guard next == previous else {
                snapshot = next
                throw GoalStorageError.stale
            }
            try change(&next)
            try disk.save(next, for: previous.owner)
            snapshot = next
            writeFailed = false
            return true
        } catch { writeFailed = true; return false }
    }
}

/// A removable composer context, scoped to the current authenticated conversation.
/// It never invokes a goal endpoint or automatically submits a message.
struct GoalChatContext: Equatable {
    let scope: CocoSettingsScope
    let conversation: String
    let goal: GoalItem?
    let category: String
    let kind: GoalKind

    var quote: String {
        if let goal { return "\(goal.kind.label): \(goal.title)\n\(goal.detail)" }
        return kind == .objective ? "Plan a personal goal · \(category)" : "Plan something to track · \(category)"
    }

    var instruction: String {
        if goal != nil {
            return "Discuss this personal plan. Suggest changes for me to review; do not assume completion or change any saved goals, schedules, files or external services."
        }
        return "Help me refine this \(kind.label.lowercased()) in \(category). Ask what I want to achieve or track, what success means, and what steps would be realistic. Propose a short title, plan and milestones for my review. Do not start autonomous work or create schedules; I will save the plan myself."
    }

    func prompt(_ message: String) -> String {
        "\(instruction)\n\nContext:\n\(quote)\n\nMy message:\n\(message)"
    }
}

private func successHaptic() {
    UINotificationFeedbackGenerator().notificationOccurred(.success)
}

/// One burst of confetti flecks from a point: small rounded
/// pieces in mixed colours, thrown out with a little gravity,
/// spinning, gone in just over a second. Exists only while a
/// burst is live, so nothing ticks at rest.
private struct ConfettiBurst: View {
    var onFinished: () -> Void = {}

    private struct Piece {
        var angle: Double, speed: Double, spin: Double
        var width: Double, height: Double, colour: Color
    }

    private var pieces: [Piece] {
        // A tiny seeded generator, so every frame of the one
        // burst agrees on the same pieces.
        var state: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
        }
        let colours: [Color] = [.green, .yellow, .purple, .blue, .pink, .orange, Color(white: 0.72)]
        return (0..<26).map { _ in
            Piece(angle: next() * 2 * .pi,
                  speed: 70 + next() * 180,
                  spin: (next() - 0.5) * 11,
                  width: 6 + next() * 4, height: 3.5 + next() * 2.5,
                  colour: colours[Int(next() * Double(colours.count)) % colours.count])
        }
    }

    @State private var start = Date()

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { ctx, size in
                let t = timeline.date.timeIntervalSince(start)
                if t < 1.25 {
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    for p in pieces {
                        let x = c.x + cos(p.angle) * p.speed * t
                        let y = c.y + sin(p.angle) * p.speed * t + 170 * t * t
                        let fade = t < 0.8 ? 1.0 : max(0, 1 - (t - 0.8) / 0.45)
                        var rect = Path(roundedRect: CGRect(x: -p.width / 2, y: -p.height / 2,
                                                            width: p.width, height: p.height),
                                        cornerRadius: 1.5)
                        rect = rect.applying(CGAffineTransform(translationX: x, y: y).rotated(by: p.spin * t))
                        ctx.fill(rect, with: .color(p.colour.opacity(fade)))
                    }
                }
            }
        }
        .task {
            try? await Task.sleep(for: .milliseconds(1300))
            onFinished()
        }
        .allowsHitTesting(false)
    }
}

/// The six-dot grip on the "Show more" row.
private struct GripDots: View {
    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle().fill(.secondary).frame(width: 4, height: 4)
                    }
                }
            }
        }
    }
}


private struct GoalCreationRequest: Identifiable {
    let id = UUID()
    let scope: CocoSettingsScope
    let kind: GoalKind
}

struct GoalsView: View {
    @ObservedObject var store: GoalStore
    let scope: CocoSettingsScope?
    var optionsRequest: UUID = UUID()
    var onDiscuss: (GoalItem) -> Bool
    var onPlan: (GoalKind, String) -> Bool
    @EnvironmentObject private var connection: HermesConnection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var bursts: Set<UUID> = []
    @State private var selection: GoalItem?
    @State private var creating: GoalCreationRequest?
    @State private var deleteTarget: GoalItem?
    @State private var showCompleted = false
    @State private var showSubtitles = true
    @State private var showOptions = false
    @State private var chatUnavailable = false

    private var items: [GoalItem] { store.visible(scope)?.items ?? [] }
    private var tracking: [GoalItem] { items.filter { $0.kind == .tracking && $0.status != .completed && $0.status != .retired } }
    private var objectives: [GoalItem] { items.filter { $0.kind == .objective && $0.status != .completed && $0.status != .retired } }
    private var archived: [GoalItem] { items.filter { $0.status == .completed || $0.status == .retired } }

    var body: some View {
        TabPage {
            Text("Goals").font(.largeTitle.bold()).padding(.bottom, 20)
            if let current = scope, store.visible(current) != nil {
                if store.writeFailed {
                    Label("Could not save your change. Review the current plan and try again.", systemImage: "exclamationmark.circle")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Circle().fill(Color.green.opacity(0.18)).frame(width: 24, height: 24)
                        .overlay(Circle().fill(.green).frame(width: 8, height: 8))
                    Text("Tracking").font(.title3.weight(.semibold)).foregroundStyle(.green)
                    Spacer()
                    Button { creating = GoalCreationRequest(scope: current, kind: .tracking) } label: {
                        Image(systemName: "plus").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Track something new")
                    .accessibilityIdentifier("goals.track")
                }
                if tracking.isEmpty {
                    Text("Nothing to track yet. Keep an eye on something that matters to you.")
                        .foregroundStyle(.secondary).padding(.bottom, 16)
                }
                ForEach(expanded ? tracking : Array(tracking.prefix(4))) { goal in
                    row(goal)
                }
                if tracking.count > 4 {
                    Button {
                        withAnimation(reduceMotion ? nil : .ui) { expanded.toggle() }
                    } label: {
                        HStack(spacing: 16) {
                            GripDots().frame(width: 28)
                            Text(expanded ? "Show less" : "Show \(tracking.count - 4) more")
                                .font(.body.weight(.medium)).foregroundStyle(.secondary)
                            Spacer()
                        }.padding(.vertical, 16).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Divider()
                }
                if !objectives.isEmpty {
                    Text("Your goals").font(.title3.weight(.semibold)).padding(.top, 24)
                    ForEach(objectives) { goal in
                        row(goal)
                    }
                }
                if !archived.isEmpty {
                    Button {
                        withAnimation(reduceMotion ? nil : .ui) { showCompleted.toggle() }
                    } label: {
                        HStack {
                            Text("Completed and retired (\(archived.count))").font(.headline)
                            Spacer()
                            Image(systemName: showCompleted ? "chevron.up" : "chevron.down")
                        }.padding(.vertical, 12).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("goals.history")
                    if showCompleted {
                        ForEach(archived) { goal in row(goal) }
                    }
                }
                Divider()
                Button { creating = GoalCreationRequest(scope: current, kind: .objective) } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Create a goal").font(.title3.weight(.semibold))
                        Text("Tell me what you're working towards and we'll shape a plan that fits your life.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.leading)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 24).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier("goals.create")
                ForEach(GoalItem.categories, id: \.self) { category in
                    Button { if !onPlan(.objective, category) { chatUnavailable = true } } label: {
                        HStack(spacing: 10) {
                            Image(systemName: GoalItem.categoryIcon(category))
                                .font(.system(size: 21, weight: .regular))
                                .foregroundStyle(.secondary)
                                .frame(width: 22)
                                .accessibilityHidden(true)
                            Text(category).font(.body.weight(.medium))
                            Spacer()
                            Image(systemName: "plus").font(.body).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }.frame(minHeight: 56).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                Text("Goals and progress are saved on this device for the current profile. Tracking does not run automatically.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 16)
            } else {
                Text(store.status == .failed ? "Your goals could not be read safely." :
                     store.status == .unidentified ? "Connect to an identified Hermes installation to access goals." :
                     "Connect to Hermes to see your personal goals.")
                    .foregroundStyle(.secondary)
                if store.status == .failed {
                    Button("Try again") {
                        if let scope, scope.isCurrent(connection) { store.activate(scope) }
                    }.frame(minHeight: 44)
                }
            }
        }
        .onChange(of: scope) { _, _ in
            selection = nil
            creating = nil
            deleteTarget = nil
            expanded = false
            showCompleted = false
            showOptions = false
            showSubtitles = true
            bursts = []
            chatUnavailable = false
        }
        .onChange(of: optionsRequest) { _, _ in
            if let scope, scope.isCurrent(connection), store.visible(scope) != nil { showOptions = true }
        }
        .confirmationDialog("Goals", isPresented: $showOptions, titleVisibility: .visible) {
            Button(showSubtitles ? "Hide subtitles" : "Show subtitles") { showSubtitles.toggle() }
            if !archived.isEmpty {
                Button(showCompleted ? "Hide completed goals" : "Show completed goals") { showCompleted.toggle() }
            }
            if let scope, scope.isCurrent(connection) {
                Button("Create a goal") { creating = GoalCreationRequest(scope: scope, kind: .objective) }
                Button("Track something new") { creating = GoalCreationRequest(scope: scope, kind: .tracking) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $creating) { request in
            if store.visible(request.scope) != nil {
                GoalCreationSheet(kind: request.kind, onPlan: { category in
                    guard request.scope.isCurrent(connection), onPlan(request.kind, category) else { return false }
                    creating = nil
                    return true
                }, onSave: { goal in
                    store.mutate(request.scope, connection: connection) { try $0.insert(goal) }
                })
                .presentationDetents([.large])
            }
        }
        .sheet(item: $selection) { selected in
            if let scope, store.visible(scope) != nil {
                GoalDetailSheet(store: store, scope: scope, goalID: selected.id, onDiscuss: { goal in
                    guard onDiscuss(goal) else { return false }
                    selection = nil
                    return true
                })
            }
        }
        .alert("Chat is not ready", isPresented: $chatUnavailable) {
            Button("OK", role: .cancel) {}
        } message: { Text("Open a connected conversation before discussing your plan.") }
        .confirmationDialog("Delete this goal?", isPresented: Binding(
            get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
            titleVisibility: .visible, presenting: deleteTarget) { goal in
                Button("Delete goal", role: .destructive) {
                    if let scope { _ = store.mutate(scope, connection: connection) { try $0.delete(goal) } }
                    deleteTarget = nil
                }
                Button("Cancel", role: .cancel) { deleteTarget = nil }
            } message: { _ in
                Text("This removes the local plan and its progress. It does not delete any Hermes conversation, task or file.")
            }
    }

    private func row(_ goal: GoalItem) -> some View {
        let isDone = goal.status == .completed
        return HStack(alignment: .top, spacing: 0) {
            Button {
                guard let scope else { return }
                let next: GoalStatus = isDone ? .active : .completed
                if store.mutate(scope, connection: connection, change: { snapshot in
                    try snapshot.update(goal) { try $0.changeStatus(next) }
                }) {
                    if next == .completed {
                        showCompleted = true
                        successHaptic()
                        if !reduceMotion {
                            bursts.insert(goal.id)
                            Task {
                                try? await Task.sleep(for: .milliseconds(1400))
                                bursts.remove(goal.id)
                            }
                        }
                    } else { haptic() }
                }
            } label: {
                ZStack {
                    if isDone {
                        RoundedRectangle(cornerRadius: 5).fill(Color(white: 0.58))
                        Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.black.opacity(0.8))
                    } else {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(Color.secondary.opacity(0.7), lineWidth: 1.5)
                    }
                }.frame(width: 21, height: 21)
                    .frame(width: 44, height: 44, alignment: .top).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isDone ? "Reopen \(goal.title)" : "Complete \(goal.title)")
            .accessibilityIdentifier("goals.complete." + goal.id.uuidString)
            .padding(.leading, -12)
            .overlay {
                if bursts.contains(goal.id) {
                    ConfettiBurst { bursts.remove(goal.id) }.frame(width: 300, height: 300).accessibilityHidden(true)
                }
            }
            Button { selection = goal } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(goal.title).font(.headline)
                    if showSubtitles {
                        Text(goal.detail).foregroundStyle(.secondary).lineLimit(3)
                    }
                    if goal.status != .active {
                        Text(goal.status.label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .multilineTextAlignment(.leading).contentShape(Rectangle())
            }.buttonStyle(.plain).opacity(isDone ? 0.55 : 1)
                .accessibilityIdentifier("goals.row." + goal.id.uuidString)
            Menu {
                Button { if !onDiscuss(goal) { chatUnavailable = true } } label: { Label("Discuss in chat", systemImage: "bubble.left") }
                Button { selection = goal } label: { Label("View details", systemImage: "list.bullet") }
                Button(role: .destructive) { deleteTarget = goal } label: { Label("Delete goal", systemImage: "trash") }
            } label: {
                MoreGlyph().frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Options for \(goal.title)")
                .accessibilityIdentifier("goals.options." + goal.id.uuidString)
        }.padding(.vertical, 12)
    }
}

private struct GoalCreationSheet: View {
    @Environment(\.dismiss) private var dismiss
    let kind: GoalKind
    let onPlan: (String) -> Bool
    let onSave: (GoalItem) -> Bool
    private enum Field: Hashable { case title, plan, steps }
    @FocusState private var field: Field?
    @State private var draftID = UUID()
    @State private var category = "Something else"
    @State private var title = ""
    @State private var plan = ""
    @State private var steps = ""
    @State private var saving = false
    @State private var failed = false
    @State private var chatUnavailable = false

    private var proposal: GoalItem {
        GoalItem(id: draftID, title: GoalItem.clean(title), detail: GoalItem.clean(plan), kind: kind, category: category,
                 milestones: steps.components(separatedBy: .newlines).map(GoalItem.clean)
                    .filter { !$0.isEmpty }.map { GoalMilestone(title: $0) })
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(kind == .objective ? "What would you like to achieve?" : "What would you like to keep track of?")
                        .font(.title2.bold())
                    Picker("Category", selection: $category) {
                        ForEach(GoalItem.categories, id: \.self) { Text($0).tag($0) }
                    }.frame(minHeight: 44)
                    Button { if !onPlan(category) { chatUnavailable = true } } label: {
                        Label("Refine in chat", systemImage: "bubble.left.and.bubble.right")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.bordered)
                    Text("When your plan is ready, return here to confirm it. Nothing is saved or sent automatically.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Divider()
                    Text("Confirm your plan").font(.title3.bold())
                    TextField("Title", text: $title).textFieldStyle(.roundedBorder)
                        .focused($field, equals: .title)
                        .submitLabel(.next)
                        .onSubmit { field = .plan }
                        .accessibilityIdentifier("goals.title").id(Field.title)
                    TextField("What does success look like?", text: $plan, axis: .vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(3...8)
                        .focused($field, equals: .plan).accessibilityIdentifier("goals.plan").id(Field.plan)
                    TextField("Milestones (one per line, optional)", text: $steps, axis: .vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(2...8).focused($field, equals: .steps).id(Field.steps)
                    if failed {
                        Text("Could not save the plan. Check your connection and storage, then try again.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Button {
                        saving = true
                        var item = proposal
                        do {
                            try item.record("Plan confirmed")
                            if onSave(item) { field = nil; dismiss(); return }
                            failed = true
                        } catch { failed = true }
                        saving = false
                    } label: {
                        Text(kind == .objective ? "Save goal" : "Save tracking")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent)
                        .disabled(saving || (try? proposal.validate()) == nil)
                        .accessibilityIdentifier("goals.save")
                    Text("This only saves your local plan. It does not set an autonomous Hermes goal or schedule a task.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding(24)
            }
            .accessibilityIdentifier("goals.creation.scroll")
            .scrollDismissesKeyboard(.interactively)
            .task(id: field) {
                guard let target = field else { return }
                // Wait for the keyboard's safe-area transition before positioning
                // the newly focused field. A focus change cancels the old task.
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard field == target, !Task.isCancelled else { return }
                reader.scrollTo(target, anchor: .center)
            }
            }
            .navigationTitle(kind == .objective ? "Create a goal" : "New tracking")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    if field == .title {
                        Button("Next") { field = .plan }.accessibilityIdentifier("goals.keyboardNext")
                    }
                    Button("Done") { field = nil }.accessibilityIdentifier("goals.keyboardDone")
                }
            }
            .alert("Chat is not ready", isPresented: $chatUnavailable) {
                Button("OK", role: .cancel) {}
            } message: { Text("Open a connected conversation before refining your plan.") }
        }
    }
}

private struct GoalDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var connection: HermesConnection
    @ObservedObject var store: GoalStore
    let scope: CocoSettingsScope
    let goalID: UUID
    let onDiscuss: (GoalItem) -> Bool
    @State private var note = ""
    @State private var step = ""
    @State private var chatUnavailable = false

    private var goal: GoalItem? { store.visible(scope)?.items.first { $0.id == goalID } }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let goal {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(goal.category).font(.subheadline).foregroundStyle(.secondary)
                        Text(goal.title).font(.largeTitle.bold())
                        Text(goal.detail).font(.body)
                        ViewThatFits(in: .horizontal) {
                            HStack { statusMenu(goal); momentumMenu(goal) }
                            VStack(alignment: .leading) { statusMenu(goal); momentumMenu(goal) }
                        }
                        Button { if !onDiscuss(goal) { chatUnavailable = true } } label: {
                            Label("Discuss in chat", systemImage: "bubble.left")
                                .font(.headline).frame(minHeight: 44)
                        }.buttonStyle(.plain)
                        Divider()
                        Text("Milestones").font(.title3.bold())
                        ForEach(goal.milestones) { milestone in
                            Button { update(goal) { try $0.toggleMilestone(milestone.id) } } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    Image(systemName: milestone.completed ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(milestone.completed ? Color.green : Color.secondary)
                                    Text(milestone.title).frame(maxWidth: .infinity, alignment: .leading)
                                        .strikethrough(milestone.completed)
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityLabel((milestone.completed ? "Reopen " : "Complete ") + milestone.title)
                        }
                        HStack {
                            TextField("Add a milestone", text: $step)
                            Button {
                                let value = GoalItem.clean(step)
                                if update(goal, change: {
                                    guard $0.milestones.count < 30 else { throw GoalStorageError.invalid }
                                    try $0.record("Added milestone: \(value)")
                                    $0.milestones.append(GoalMilestone(title: value))
                                }) { step = "" }
                            } label: { Image(systemName: "plus.circle").frame(width: 44, height: 44) }
                                .accessibilityLabel("Add milestone")
                                .disabled(!GoalItem.valid(step, limit: 480) || goal.milestones.count >= 30)
                        }
                        Divider()
                        Text("Progress").font(.title3.bold())
                        TextField("Write an update", text: $note, axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(2...6)
                        Button("Add update") {
                            if update(goal, change: { try $0.record(note) }) { note = "" }
                        }.frame(minHeight: 44).disabled(!GoalItem.valid(note, limit: 3000))
                        if store.writeFailed { Text("Change not saved. Review and try again.").foregroundStyle(.secondary) }
                        ForEach(Array(goal.history.reversed())) { event in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(event.date, format: .dateTime.day().month().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(event.text)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                        }
                    }.padding(24)
                } else {
                    Text("This goal is no longer available.").foregroundStyle(.secondary).padding()
                }
            }
            .navigationTitle("Goal details").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
            .alert("Chat is not ready", isPresented: $chatUnavailable) {
                Button("OK", role: .cancel) {}
            } message: { Text("Open a connected conversation before discussing this goal.") }
        }
    }

    private func statusMenu(_ goal: GoalItem) -> some View {
        Menu {
            ForEach(GoalStatus.allCases) { status in
                Button(status.label) { update(goal) { try $0.changeStatus(status) } }
            }
        } label: {
            Label(goal.status.label, systemImage: "chevron.down").frame(minHeight: 44)
        }.buttonStyle(.bordered)
    }

    private func momentumMenu(_ goal: GoalItem) -> some View {
        Menu {
            ForEach(GoalMomentum.allCases) { momentum in
                Button(momentum.label) {
                    update(goal) {
                        guard $0.momentum != momentum else { return }
                        try $0.record("Progress: \(momentum.label)")
                        $0.momentum = momentum
                    }
                }
            }
        } label: {
            Label(goal.momentum?.label ?? "Set progress", systemImage: "chart.line.uptrend.xyaxis").frame(minHeight: 44)
        }.buttonStyle(.bordered)
    }

    @discardableResult
    private func update(_ goal: GoalItem, change: (inout GoalItem) throws -> Void) -> Bool {
        store.mutate(scope, connection: connection) { try $0.update(goal, change) }
    }
}
