import SwiftUI
import UIKit
import Speech
import AVFoundation

// MARK: - Shared chrome

/// The profile portrait: the user's own video, looping
/// non-stop inside the round portrait, over a disc in the
/// chat theme colour. The disc is the backing for media
/// with a transparent background; a video with its own
/// background baked in simply covers it. The crop is
/// nudged up a touch so the face sits in the middle of
/// the circle, as in the reference portrait.
struct AvatarVideo: View {
    var resource: String = "Avatar"
    var isActive: Bool = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if resource == LiveStatus.paperOrbit, reduceMotion {
                Image(systemName: "doc.on.doc.fill")
                    .resizable().scaledToFit()
                    .frame(maxWidth: 22, maxHeight: 22)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geo in
                    let w = geo.size.width
                    LoopingPlayerView(resource: resource, isActive: isActive && scenePhase == .active)
                        .frame(width: w, height: w * 1104 / 832)
                        .offset(y: -w * 0.04)
                }
            }
        }
        .accessibilityHidden(true) // The adjacent status text conveys the state.
    }
}
/// One bundled video on an endless loop: AVPlayerLooper
/// re-queues it seamlessly. Sound off, no controls — a
/// living profile picture.
private struct LoopingPlayerView: UIViewRepresentable {
    var resource: String = "Avatar"
    /// The app is visible: keep the portrait moving. When the app is
    /// inactive the system suspends it, and coming back must not leave a
    /// frozen frame on the avatar.
    var isActive: Bool = true
    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        guard let url = Bundle.main.url(forResource: resource, withExtension: "mp4")
                ?? Bundle.main.url(forResource: "Avatar", withExtension: "mp4")
        else { return view }
        let player = AVQueuePlayer()
        player.isMuted = true
        view.looper = AVPlayerLooper(player: player,
                                     templateItem: AVPlayerItem(url: url))
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspectFill
        if isActive { player.play() }
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        guard let player = uiView.playerLayer.player else { return }
        if !isActive { player.pause() }
        else if player.rate == 0 { player.play() }
    }

    static func dismantleUIView(_ uiView: PlayerLayerView, coordinator: ()) {
        uiView.playerLayer.player?.pause()
        uiView.looper?.disableLooping()
        uiView.playerLayer.player = nil
    }
}

private final class PlayerLayerView: UIView {
    var looper: AVPlayerLooper?
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct HeaderTransitionKey: Equatable {
    let conversationID: String?
    let reduceMotion: Bool
}

struct TopChrome: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tab: AppTab
    var profileNS: Namespace.ID
    var avatarSize: AvatarSize = .large
    /// The app is visible; the avatar keeps its loop running.
    var isActive: Bool = true
    var showsSidebarButton: Bool = true
    var conversationID: String? = nil
    var conversationTitle: String = "Chat"
    var otherApprovalCount = 0
    @State private var titleVisible = true
    @State private var portraitOffset: CGFloat = 100
    @State private var portraitOpacity: Double = 0
    @State private var presentedConversationID: String?
    var onFeedOptions: () -> Void
    var onMoreOptions: () -> Void = {}
    var onAvatar: () -> Void = {}
    var onMenu: () -> Void
    @Environment(\.themeColor) private var themeColor
    @EnvironmentObject private var presence: PresenceStore

    private var headerStatus: String {
        if otherApprovalCount > 0 && presence.state == .idle {
            return otherApprovalCount == 1 ? "Approval in another chat" : "\(otherApprovalCount) approvals in other chats"
        }
        // Idle is name-only on every tab; a status line appears
        // only when there is a state worth naming (working,
        // waiting, offline, connecting).
        let chatQuiet = tab == .chat && presence.state != .working && presence.state != .waiting
        return chatQuiet || presence.state == .idle ? "" : presence.statusLine
    }

    private var nameFont: Font {
        switch avatarSize {
        case .small: return .system(size: 14, weight: .semibold)
        case .medium, .large, .hidden: return .system(size: 16, weight: .semibold)
        case .extraLarge: return .system(size: 18, weight: .semibold)
        }
    }

    var body: some View {
        // The avatar is centred on the screen itself, not between the side
        // buttons: it sits in its own layer, dead centre, and the two side
        // buttons (always the same 44pt circle, or an empty 44pt space) are
        // laid over the edges. Symmetry never depends on button widths.
        ZStack(alignment: .top) {
            Button {
                haptic(); onAvatar()
            } label: {
                VStack(spacing: 0) {
                    // The avatar: the looping video portrait
                    // on a disc in the chat theme colour.
                    // Hidden (Appearance) removes the disc
                    // and leaves only the name.
                    if avatarSize != .hidden {
                        ZStack {
                            Circle()
                                .fill(themeColor)
                            if tab != .chat || (conversationID != nil && conversationID == presentedConversationID && portraitOpacity > 0) {
                                AvatarVideo(resource: presence.videoResource, isActive: isActive)
                                    .id(presence.videoResource)
                                    .transition(.opacity)
                            }
                        }
                        .frame(width: avatarSize.disc, height: avatarSize.disc)
                        .clipShape(Circle())
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: presence.videoResource)
                        // The profile cover zooms out of this
                        // portrait — the system's transition,
                        // sourced on the picture itself.
                        .matchedTransitionSource(id: "profile", in: profileNS)
                    }
                    StatusGlass(status: headerStatus, nameFont: nameFont)
                    .id(conversationID)
                    .offset(y: avatarSize == .hidden ? 0 : -12)
                }
                .animation(.spring(response: 0.4, dampingFraction: 0.85), value: avatarSize)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("header.avatar")
            .accessibilityValue(otherApprovalCount > 0 ? "\(otherApprovalCount) approvals in other conversations" : "")
            .offset(x: tab == .chat ? portraitOffset : 0)
            .opacity(tab == .chat ? (conversationID != nil && conversationID == presentedConversationID ? portraitOpacity : 0) : 1)
            .allowsHitTesting(tab != .chat || (conversationID != nil && conversationID == presentedConversationID && portraitOpacity > 0.99))
            .accessibilityHidden(tab == .chat && (conversationID == nil || conversationID != presentedConversationID || portraitOpacity < 0.99))

            if tab == .chat {
                HStack {
                    Text(conversationTitle)
                        .font(.system(size: 17, weight: .semibold))
                        .lineLimit(1)
                        .opacity(titleVisible || conversationID == nil || conversationID != presentedConversationID ? 1 : 0)
                        .offset(x: titleVisible || conversationID == nil || conversationID != presentedConversationID ? 0 : -14)
                        .accessibilityHidden(!(titleVisible || conversationID == nil || conversationID != presentedConversationID))
                    Spacer(minLength: 0)
                }
                .padding(.leading, 58)
                .padding(.trailing, 58)
                .frame(height: 44)
                .accessibilityHidden(!(titleVisible || conversationID == nil || conversationID != presentedConversationID))
                .allowsHitTesting(false)
            }

            HStack(alignment: .top) {
                if showsSidebarButton {
                    Button {
                        haptic(); onMenu()
                    } label: {
                        TwoStrokeMenuGlyph()
                            .frame(width: 44, height: 44)
                            .glass(in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Menu")
                } else {
                    Color.clear.frame(width: 44, height: 44).allowsHitTesting(false)
                }
                Spacer()
                trailingButton
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .task(id: HeaderTransitionKey(conversationID: conversationID, reduceMotion: reduceMotion)) {
            guard let identity = conversationID else {
                titleVisible = true; portraitOffset = 100; portraitOpacity = 0
                presentedConversationID = nil
                return
            }
            if reduceMotion {
                presentedConversationID = identity
                titleVisible = false; portraitOffset = 0; portraitOpacity = 1
                return
            }
            var instant = Transaction(); instant.disablesAnimations = true
            withTransaction(instant) {
                titleVisible = true; portraitOffset = 100; portraitOpacity = 0
                presentedConversationID = identity
            }
            do {
                try await Task.sleep(for: .seconds(2))
                try Task.checkCancellation()
                withAnimation(.easeOut(duration: 0.15)) { titleVisible = false }
                try await Task.sleep(for: .milliseconds(150))
                try Task.checkCancellation()
                withAnimation(.easeOut(duration: 0.18)) { portraitOffset = 0 }
                withAnimation(.easeOut(duration: 0.45)) { portraitOpacity = 1 }
            } catch { return }
        }
    }

    @ViewBuilder private var trailingButton: some View {
        switch tab {
        case .chat:
            // No Invite in Hermes. An empty circle-sized space keeps the
            // header layout identical on every tab.
            Color.clear.frame(width: 44, height: 44)
        case .feed:
            // Sliders opens the Feed instructions sheet directly, like the
            // customize pill under the Feed title. No menu, no
            // personalization window.
            Button(action: onFeedOptions) {
                TwoSliderGlyph()
                    .frame(width: 44, height: 44)
                    .glass(in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Feed instructions")
            .accessibilityIdentifier("feed.options")
        case .ideas:
            Color.clear.frame(width: 44, height: 44).allowsHitTesting(false)
        case .goals, .library:
            GlassCircleButton(icon: "ellipsis", label: "More options", action: onMoreOptions)
                .accessibilityIdentifier("tab.moreOptions")
        }
    }
}

/// The reference header's left control: two soft rounded strokes,
/// wider and airier than the three-line system symbol.
struct TwoStrokeMenuGlyph: View {
    var body: some View {
        VStack(spacing: 6) {
            Capsule().frame(width: 20, height: 2.2)
            Capsule().frame(width: 20, height: 2.2)
        }
        .foregroundStyle(.primary)
        .accessibilityHidden(true)
    }
}

/// The reference Feed control: two slider rows, knobs offset in
/// opposite directions, soft rounded strokes throughout.
struct TwoSliderGlyph: View {
    var body: some View {
        VStack(spacing: 7) {
            sliderRow(knobOffset: 4)
            sliderRow(knobOffset: -4)
        }
        .foregroundStyle(.primary)
        .accessibilityHidden(true)
    }

    private func sliderRow(knobOffset: CGFloat) -> some View {
        ZStack {
            Capsule().frame(width: 21, height: 2.4)
            Circle()
                .stroke(lineWidth: 2.2)
                .background(Circle().fill(Color.clear))
                .frame(width: 7.5, height: 7.5)
                .offset(x: knobOffset)
        }
        .frame(width: 21, height: 7.5)
    }
}

/// A single animated fraction owns both the native glass frame and the text
/// overlay. The outgoing label contracts with the space it actually has, and
/// the incoming label grows into the same space. Neither runs its own animation.
/// This is a deliberate deviation from the reference design, whose bubble resizes on its own
/// spring while the text cross-fades (`SizeTransform` + 200 ms fade): the owner
/// asked for the glass and its text to resize together (C7). A change to empty
/// uses the same fraction, so the bubble shrinks with its text instead of
/// vanishing; Reduce Motion snaps every change.
private struct StatusGlass: View {
    let status: String
    let nameFont: Font
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var fontSize: CGFloat = 12
    @State private var left: String
    @State private var right: String
    @State private var progress: CGFloat = 0
    @State private var latest: String
    @State private var transitionID: UUID?

    init(status: String, nameFont: Font) {
        self.status = status
        self.nameFont = nameFont
        _left = State(initialValue: status)
        _right = State(initialValue: status)
        _latest = State(initialValue: status)
    }

    private var current: String { progress == 0 ? left : right }

    var body: some View {
        StatusGlassFrame(left: left, right: right, nameFont: nameFont, fontSize: fontSize,
                         leftWidth: measuredWidth(left), rightWidth: measuredWidth(right), progress: progress)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Hermes")
            .accessibilityValue(status)
            .onChange(of: status) { _, value in update(value) }
            .onChange(of: reduceMotion) { _, enabled in if enabled { update(status) } }
    }

    private func measuredWidth(_ text: String) -> CGFloat {
        let measured = (text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: fontSize)]).width
        return min(StatusPillPresentation.maxTextWidth, max(1, ceil(measured) + 2))
    }

    private func update(_ value: String) {
        latest = value
        // An end shrinks the bubble and fades its text as one motion instead of
        // vanishing; it still starts at once and never waits behind a queued line.
        let shrinking = StatusPillPresentation.shrinksToEmpty(from: current, to: value, reduceMotion: reduceMotion)
        if !shrinking, StatusPillPresentation.shouldSnap(from: current, to: value, reduceMotion: reduceMotion) {
            // Invalidate any in-flight completion before publishing the
            // newest status. An old callback cannot resurrect a cleared or
            // answered request, or queue another visual transition.
            transitionID = nil
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                left = value
                right = value
                progress = 0
            }
        } else if shrinking, transitionID != nil {
            // A transition is in flight: its incoming side becomes the empty
            // state, so width, height and text keep sharing the one fraction.
            if progress == 1 { right = value } else { left = value }
        } else if transitionID == nil, value != current {
            let id = UUID()
            transitionID = id
            let toRight = progress == 0
            if toRight { right = value } else { left = value }
            withAnimation(.easeInOut(duration: StatusPillPresentation.transitionDuration), completionCriteria: .logicallyComplete) {
                progress = toRight ? 1 : 0
            } completion: {
                guard transitionID == id else { return }
                transitionID = nil
                if latest != current { update(latest) }
            }
        }
    }
}

private struct StatusGlassFrame: View, Animatable {
    let left: String
    let right: String
    let nameFont: Font
    let fontSize: CGFloat
    let leftWidth: CGFloat
    let rightWidth: CGFloat
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let t = min(CGFloat(1), max(0, progress))
        let a = leftWidth
        let b = rightWidth
        let width = a + (b - a) * t
        let showingLeft = t < 0.5
        let labelOpacity = left == right ? 1 : abs(2 * t - 1).squareRoot()
        VStack(spacing: 0) {
            Text("Hermes").font(nameFont)
            Color.clear.frame(width: width, height: ceil(UIFont.systemFont(ofSize: fontSize).lineHeight) * ((left.isEmpty ? 0 : 1) * (1 - t) + (right.isEmpty ? 0 : 1) * t))
                .overlay {
                    label(showingLeft ? left : right, fit: width,
                          natural: showingLeft ? a : b, opacity: labelOpacity)
                }
        }
        .padding(.horizontal, 14).padding(.vertical, 5)
        .glass(in: Capsule())
        // This view is already evaluated at the presentation fraction. Do not
        // start another implicit frame or opacity animation inside it.
        .transaction { $0.animation = nil }
    }

    private func label(_ value: String, fit: CGFloat, natural: CGFloat, opacity: CGFloat) -> some View {
        Text(value)
            .font(.system(size: fontSize)).foregroundStyle(.secondary).lineLimit(1)
            .frame(width: natural)
            .scaleEffect(min(1, fit / natural))
            .opacity(opacity)
            .accessibilityHidden(true)
    }
}

struct ConversationMenu: View {
    var controlsAvailable: Bool
    var busy: Bool
    var changeModel: () -> Void
    var compact: () -> Void
    var newChat: () -> Void
    var manageAvailable: Bool = false
    var archive: () -> Void = {}
    var delete: () -> Void = {}

    var body: some View {
        Menu {
            Button(action: changeModel) { Label("Change Model", systemImage: "cpu") }
                .disabled(!controlsAvailable || busy)
            Button(action: compact) { Label(busy ? "Compacting…" : "Compact Chat", systemImage: "arrow.down.right.and.arrow.up.left") }
                .disabled(!controlsAvailable || busy)
            Divider()
            Button(action: newChat) { Label("New Chat", systemImage: "square.and.pencil") }
            Divider()
            Button(action: archive) { Label("Archive Chat", systemImage: "archivebox") }
                .disabled(!manageAvailable)
            Button(role: .destructive, action: delete) { Label("Delete Chat", systemImage: "trash") }
                .disabled(!manageAvailable)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 22, height: 22)
        }
        .accessibilityLabel("Chat options")
        .controlSize(.mini)
    }
}

/// One presentation value owns both the sheet identity and its captured
/// operations. Never toggle a Boolean sheet separately from its required data.
struct ConversationModelPresentation: Identifiable {
    let id = UUID()
    let load: () async throws -> HermesChat.ModelOptions
    let select: (String, String, String?) async throws -> HermesChat.ControlResult
}

struct ConversationModelPicker: View {
    let load: () async throws -> HermesChat.ModelOptions
    let select: (String, String, String?) async throws -> HermesChat.ControlResult
    @Environment(\.dismiss) private var dismiss
    @State private var options: HermesChat.ModelOptions?
    @State private var selectedProvider: String?
    @State private var query = ""
    @State private var loading = true
    @State private var fetchID = UUID()
    @State private var saving = false
    @State private var error: String?
    @State private var confirmation: Confirmation?
    @State private var showConfirmation = false

    private struct Confirmation {
        let model: String
        let provider: String
        let token: String
        let message: String
    }

    private var provider: HermesChat.ModelOptions.Provider? {
        options?.providers.first { $0.slug == selectedProvider }
    }

    private var visibleModels: [String] {
        (provider?.models ?? []).filter {
            query.isEmpty || HermesChat.ModelOptions.label(for: $0).localizedCaseInsensitiveContains(query)
                || $0.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if let options, !options.providers.isEmpty {
                    Section {
                        Picker("Provider", selection: $selectedProvider) {
                            ForEach(options.providers) { row in Text(row.name).tag(Optional(row.slug)) }
                        }
                    }
                    Section("Models") {
                        if visibleModels.isEmpty {
                            Text(query.isEmpty ? "No models for this provider" : "No matching models")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(visibleModels, id: \.self) { model in
                            if let provider {
                                let selected = provider.matches(options.provider) && model == options.model
                                Button {
                                    Task { await apply(model, provider: provider.slug) }
                                } label: {
                                    HStack {
                                        Text(HermesChat.ModelOptions.label(for: model)).foregroundStyle(.primary)
                                        Spacer()
                                        if selected { Image(systemName: "checkmark").fontWeight(.semibold) }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .disabled(saving || selected)
                                .accessibilitySelected(selected)
                            }
                        }
                    }
                } else if loading {
                    ProgressView("Loading models…")
                        .accessibilityIdentifier("modelPicker.loading")
                } else if error == nil {
                    Text("No configured providers are available.").foregroundStyle(.secondary)
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.secondary)
                            .accessibilityIdentifier("modelPicker.error")
                        if options == nil { Button("Try Again") { loading = true; fetchID = UUID() }.disabled(loading) }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search models")
            .onChange(of: selectedProvider) { _, _ in query = "" }
            .navigationTitle("Change Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() }.disabled(saving) }
                if saving { ToolbarItem(placement: .topBarTrailing) { ProgressView() } }
            }
            .alert("Confirm Model Change", isPresented: $showConfirmation, presenting: confirmation) { request in
                Button("Switch Model") { Task { await apply(request.model, provider: request.provider, token: request.token) } }
                Button("Cancel", role: .cancel) {}
            } message: { request in Text(request.message) }
            .task(id: fetchID) { await fetch() }
        }
        .interactiveDismissDisabled(saving)
    }

    private func fetch() async {
        error = nil
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            let catalog = try await load()
            try Task.checkCancellation()
            options = catalog
            selectedProvider = catalog.providers.first { $0.matches(catalog.provider) }?.slug
                ?? catalog.providers.first?.slug
        } catch {
            guard !Task.isCancelled else { return }
            self.error = (error as? LocalizedError)?.errorDescription ?? "Couldn’t load models from the Mac."
        }
    }

    private func apply(_ model: String, provider: String, token: String? = nil) async {
        guard !saving else { return }
        saving = true
        error = nil
        defer { saving = false }
        do {
            switch try await select(model, provider, token) {
            case .changed, .noChange: dismiss()
            case .deferred: error = "The Mac queued this model for the next turn."
            case let .confirm(token, message):
                confirmation = Confirmation(model: model, provider: provider, token: token, message: message)
                showConfirmation = true
            }
        } catch { self.error = (error as? LocalizedError)?.errorDescription ?? "Couldn’t switch models." }
    }
}
