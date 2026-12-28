import SwiftUI
import os
import UIKit

/// A held message plus its row's screen frame, so the hold overlay
/// can re-render it in place.
struct HeldMessage {
    let message: ChatMessage
    let frame: CGRect
}

struct RootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(StorageKey.chatTheme) private var chatTheme: ChatTheme = .sand
    @AppStorage(StorageKey.avatarSize) private var avatarSize: AvatarSize = .large
    @AppStorage(StorageKey.appMode) private var appMode: AppMode = .system
    @Namespace private var profileNS

    @State private var tab: AppTab = RootView.libraryAcceptanceFixture ? .library : (RootView.goalsAcceptanceFixture ? .goals : (RootView.ideasAcceptanceFixture ? .ideas : (RootView.feedAcceptanceFixture ? .feed : .chat)))
    // Screenshot aid: launch with -openPanel or HERMES_OPEN_PANEL=1.
    @State private var showPanel = CommandLine.arguments.contains("-openPanel")
        || ProcessInfo.processInfo.environment["HERMES_OPEN_PANEL"] == "1"
    @State private var dragX: CGFloat = 0
    @State private var showSettings = false
    @State private var showConnectors = false
    @State private var showSkills = false
    @StateObject private var skillsStore = SkillsStore()
    @StateObject private var connectorsStore = ConnectorsStore()
    @StateObject private var toolsetsStore = ToolsetsStore()
    @State private var showToolsets = false
    @State private var showUsage = false
    @State private var modelPresentation: ConversationModelPresentation?
    @State private var compactTarget: HermesChat.ControlTarget?
    @State private var confirmCompaction = false
    @State private var compacting = false
    @State private var actionTarget: HermesChat.ConversationActionTarget?
    @State private var confirmArchive = false
    @State private var confirmDelete = false
    @State private var showControlNotice = false
    @State private var controlNotice = ""
    @State private var showProfile = false
    @StateObject private var presence = PresenceStore(persistHistory: !RootView.offlineChromeFixture)
    @StateObject private var connection = HermesConnection(loadSavedServer: !RootView.offlineChromeFixture, offlineFixture: RootView.offlineChromeFixture)
    @StateObject private var chat = HermesChat()
    @State private var showFeedInstructions = false
    @State private var goalsOptionsRequest = UUID()
    @State private var libraryOptionsRequest = UUID()
    @FocusState private var feedEditorFocused: Bool
    @State private var sheetProgress: CGFloat = 0
    @StateObject private var feedStore = FeedStore(disk: RootView.feedDisk, hostClient: RootView.personalization,
                                interactionSink: RootView.personalization)
    @StateObject private var ideaStore = RootView.makeIdeaStore()
    @StateObject private var goalStore = RootView.makeGoalStore()
    @State private var goalContext: GoalChatContext?
    @State private var feedEditorScope: CocoSettingsScope?
    @State private var feedEditorTransition = UUID()
    @State private var feedDiscussion: FeedDiscussion?
    private var feedScope: CocoSettingsScope? { CocoSettingsScope(connection) }
    @State private var messages = RootView.initialMessages()
    @Environment(\.scenePhase) private var scenePhase
    // The composer's reply attachment, set by Discuss in the feed or by
    // swiping or holding an assistant message.
    @State private var replyQuote: String?
    /// Text handed to the composer from elsewhere (a job's
    /// "Edit in chat"); the composer takes it and clears it.
    @State private var composerDraft: String?
    @State private var focusRequest = 0
    @State private var held: HeldMessage?
    @State private var sourcesFor: ChatMessage?
    @State private var pickerFor: ChatMessage?
    @State private var selectFor: ChatMessage?
    @State private var chatScrolledUp = false
    @State private var scrollToBottom = 0

    // A single, immutable origin for each recognized dismissal pan.
    @State private var dismissal: SidebarDismissal?
#if DEBUG
    @State private var sidebarPreviewApplied = false
    @State private var dismissalProbe = SidebarDismissalProbe()
    @State private var dismissalProbeSummary = ""
    private static let dismissalProbeEnabled = CommandLine.arguments.contains("-sidebarGestureProbe")
    // Explicit, offline-only visual fixture. Use the same state and layout
    // path as the real sidebar, never a separate imitation of its rendering.
    private static var sidebarPreviewProgress: CGFloat? {
        let arguments = CommandLine.arguments
        guard offlineChromeFixture,
              arguments.contains("-sidebarAppearanceFixture"),
              let index = arguments.firstIndex(of: "-sidebarPreviewProgress"),
              arguments.indices.contains(index + 1),
              let value = Double(arguments[index + 1]), value.isFinite,
              (0...1).contains(value) else { return nil }
        return CGFloat(value)
    }
#endif

    private var sheetOpen: Bool { sheetProgress > 0.02 }

    private var headerConversationID: String? {
        presence.shownConversation ?? (Self.offlineChromeFixture ? "offline-demo" : nil)
    }

    private var headerConversationTitle: String {
        guard let id = headerConversationID, let address = connection.server?.address else {
            return Self.offlineChromeFixture ? "Demo conversation" : "Chat"
        }
        if let row = chat.sessions.first(where: { HermesChat.cacheID(address, connection.currentProfile, $0.id) == id }) {
            return chat.isMainChat(row.id) ? "Main chat" : row.title
        }
        if let key = chat.mainKey, HermesChat.cacheID(address, connection.currentProfile, key) == id { return "Main chat" }
        return "Chat"
    }

    /// The requests in the chat that still wait on him: the one
    /// list the presence and the profile's Permissions page read.
    private var openRequests: [OpenRequest] { OpenRequest.from(messages) }

    // MARK: - Chat persistence
    //
    // The conversation lives on the phone, not only on
    // the host: it is restored before any connection and
    // saved as it changes, so leaving the app — or a bad
    // reload — can never leave him looking at a blank
    // chat where his conversation was.

    private static var chatFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("hermes-chat.json")
    }

    private static var feedAcceptanceFixture: Bool {
#if DEBUG
        CommandLine.arguments.contains("-feedAcceptanceFixture")
#else
        false
#endif
    }

    private static var ideasAcceptanceFixture: Bool {
#if DEBUG
        CommandLine.arguments.contains("-ideasAcceptanceFixture")
#else
        false
#endif
    }

    private static var goalsAcceptanceFixture: Bool {
#if DEBUG
        CommandLine.arguments.contains("-goalsAcceptanceFixture")
#else
        false
#endif
    }

    private static var libraryAcceptanceFixture: Bool {
#if DEBUG
        CommandLine.arguments.contains("-libraryAcceptanceFixture")
#else
        false
#endif
    }

    private static var nativeAcceptanceFixture: Bool {
        feedAcceptanceFixture || ideasAcceptanceFixture || goalsAcceptanceFixture || libraryAcceptanceFixture
    }

    private static func makeGoalStore() -> GoalStore {
#if DEBUG
        if offlineChromeFixture {
            let args = CommandLine.arguments
            let run = args.firstIndex(of: "-goalsFixtureRun").flatMap { index in
                args.indices.contains(index + 1) ? UUID(uuidString: args[index + 1]) : nil
            } ?? UUID()
            return GoalStore(disk: GoalDisk(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("coco-goals-test-" + run.uuidString, isDirectory: true)))
        }
#endif
        return GoalStore()
    }

    private static func makeIdeaStore() -> IdeaStore {
#if DEBUG
        if nativeAcceptanceFixture {
            let args = CommandLine.arguments
            let run = args.firstIndex(of: "-ideasFixtureRun").flatMap { index in
                args.indices.contains(index + 1) ? UUID(uuidString: args[index + 1]) : nil
            } ?? UUID()
            let disk = IdeaDisk(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("coco-ideas-test-" + run.uuidString, isDirectory: true))
            if args.contains("-ideasDynamicFixture") {
                return IdeaStore(disk: disk, proposalReader: { input, scope in
                    guard scope.server.address == "https://ideas-fixture.invalid",
                          input.owner == FeedOwner(scope.server) else { throw IdeaStorageError.invalid }
                    return IdeaProposalFixtures.batch(owner: input.owner,
                        musician: !args.contains("-ideasGardenFixture"),
                        available: !args.contains("-ideasMissingConnectionFixture"))
                }, allowSyntheticProposalExecution: true)
            }
            return IdeaStore(disk: disk, reader: { path, query, scope in
                guard scope.server.address == "https://ideas-fixture.invalid",
                      query.contains(where: { $0.name == "profile" && $0.value == scope.profile }) else {
                    throw IdeaStorageError.invalid
                }
                let timestamp = Date().timeIntervalSince1970 - 60
                let session: [String: Any] = ["id": "creative-fixture", "profile": scope.profile,
                    "source": "desktop", "title": "Creative planning", "hidden": false,
                    "archived": false, "last_active": timestamp]
                switch path {
                case "api/sessions":
                    return (try JSONSerialization.data(withJSONObject: ["sessions": [session]]), 200)
                case "api/sessions/creative-fixture":
                    return (try JSONSerialization.data(withJSONObject: session), 200)
                case "api/sessions/creative-fixture/messages":
                    guard query.contains(where: { $0.name == "inline_images" && $0.value == "false" }),
                          query.contains(where: { $0.name == "limit" && $0.value == String(FeedContextPolicy.maxMessages) })
                    else { throw IdeaStorageError.invalid }
                    let messages: [[String: Any]] = [
                        ["role": "user", "row_id": 1, "timestamp": timestamp,
                         "content": "The music and songs need a creative direction."],
                        ["role": "user", "row_id": 2, "timestamp": timestamp,
                         "content": "The music and design could use a fresh approach."]
                    ]
                    return (try JSONSerialization.data(withJSONObject: [
                        "session_id": "creative-fixture", "profile": scope.profile, "messages": messages
                    ]), 200)
                default: return (Data(), 404)
                }
            })
        }
#endif
        if let personalization {
            // Serves only scopes with a strictly verified enrollment (ADR-072-A).
            return IdeaStore(proposalReader: { input, scope in try await personalization.ideasBatch(input, scope: scope) },
                             proposalServes: { personalization.serves($0) }, interactionSink: personalization)
        }
        return IdeaStore()
    }

    /// One shared signed bootstrap/sync owner for Feed and Ideas. It is inert
    /// unless the Keychain holds a verified enrollment for the exact scope;
    /// synthetic fixtures keep their own isolated clients.
    private static let personalization: PersonalizationSyncCoordinator? = {
#if DEBUG
        if offlineChromeFixture || nativeAcceptanceFixture || CommandLine.arguments.contains("-feedAcceptanceFixture") {
            return nil
        }
#endif
        return PersonalizationSyncCoordinator(enrollments: PersonalizationKeychainEnrollments(),
                                              transport: PersonalizationURLSessionTransport())
    }()

    private static var feedDisk: FeedDisk {
#if DEBUG
        if nativeAcceptanceFixture {
            // Unique test-run directory, separate from all real account data.
            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "-feedFixtureRun"), args.indices.contains(i + 1),
               let id = UUID(uuidString: args[i + 1]) {
                return FeedDisk(directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("coco-feed-test-" + id.uuidString, isDirectory: true))
            }
            return FeedDisk(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("coco-feed-test-" + UUID().uuidString, isDirectory: true))
        }
#endif
        return .shared
    }

    private static var offlineChromeFixture: Bool {
#if DEBUG
        nativeAcceptanceFixture || ProcessInfo.processInfo.arguments.contains("-offlineChromeFixture")
#else
        false
#endif
    }

    private static func initialMessages() -> [ChatMessage] {
        if offlineChromeFixture { return [ChatMessage(isUser: false, text: "This is a demo conversation.")] }
        // With no server this is the design sample. With one, the screen
        // shows the phone's own saved copy (possibly empty) and never the
        // sample, which would pass for his chat.
        guard let raw = Keychain.string(forKey: "hermes.server"),
              let data = raw.data(using: .utf8),
              let server = try? JSONDecoder().decode(StoredHermesServer.self, from: data) else { return [] }
        // Never attach unscoped legacy chat files or another server/profile's
        // last conversation to an authenticated session.
        if let id = ConversationCache.shared.lastID,
           id.hasPrefix(server.address + "|" + server.profileName + "|"),
           let cached = ConversationCache.shared.load(id, owner: ConversationOwner(server)) { return cached.messages }
        return []
    }

    /// Earlier builds saved the design sample as if it were his chat.
    /// A saved copy holding exactly the sample's words, none of it
    /// ever stamped by the host, is that sample and nothing else.
    static func withoutSample(_ saved: [ChatMessage]) -> [ChatMessage] {
        let sample = Set(ChatMessage.mock.map(\.text))
        return saved.filter { !($0.serverID == nil && $0.request == nil && sample.contains($0.text)) }
    }

    private func persistMessages(force: Bool = false) {
        guard !Self.nativeAcceptanceFixture, connection.server != nil else { return }
        if force { chat.persistConversation(messages) }
        else { chat.scheduleVisiblePersistence() }
    }

    var body: some View {
        GeometryReader { geo in
            // The real insets are read here, inside the safe area. Sizes
            // come from the screen, never from this reader: its height
            // follows the keyboard, and frames derived from it re-laid
            // out the whole window (glass included) on every keyboard frame.
            let insets = geo.safeAreaInsets
            let screen = screenSize()
            let panelWidth = screen.width * 0.81
            let shift = ((showPanel ? panelWidth : 0) + dragX).clamped(to: 0...max(panelWidth, 0))
            let progress = panelWidth > 0 ? shift / panelWidth : 0
            let windowRadius = max(56 * progress, 40 * sheetProgress)
            // The feed-instructions card slides in from the top and
            // pushes the window down, glued to it: one progress value
            // drives card, window and dim as a single motion.
            let sheetTop = insets.top + 8
            let editorLayout = FeedEditorLayout(screenHeight: screen.height, safeHeight: geo.size.height)
            let sheetBlock = editorLayout.blockHeight
            let sheetPush = sheetTop + sheetBlock + 22
            let windowShape = RoundedRectangle(cornerRadius: windowRadius, style: .continuous)

            ZStack(alignment: .topLeading) {
                Color.page
                .onAppear {
                    // Install the app's narration engine once: on-device
                    // titles and retrospective step copy. Tests and the
                    // debug harness build their own stores without it and
                    // exercise the deterministic path with stubs instead.
                    ActivityNarrationRuntime.installIfNeeded(for: presence)
                }

                // The panel underneath, revealed as the window slides
                // away, with a slight parallax of its own.
                SidePanel(tab: $tab, showSettings: $showSettings, isOpen: showPanel, topInset: insets.top,
                          bottomInset: insets.bottom, close: closePanel,
                          onNewChat: {
                              chat.startNewSession()
                              tab = .chat
                              closePanel()
                          },
                          onSelectSession: { key in
                              chat.switchSession(to: key)
                              tab = .chat
                              closePanel()
                          },
                          onOpenConnectors: { showConnectors = true },
                          onOpenSkills: { showSkills = true },
                          onOpenToolsets: { showToolsets = true },
                          onOpenUsage: { showUsage = true })
                    .frame(width: panelWidth, height: screen.height)
                    .offset(x: -24 * (1 - progress))
                    .accessibilityHidden(!showPanel)

                // The downward push reveals plain backdrop, not the panel.
                Color.page
                    .frame(width: screen.width, height: screen.height)
                    .opacity(sheetProgress)

                // The window: one rounded container clipping everything.
                window(insets: insets, progress: progress, panelWidth: panelWidth)
                    .frame(width: screen.width, height: screen.height)
                    .background {
                        // Lifts the window off the panel: lighter in dark
                        // mode, darker in light mode.
                        windowShape.fill(Color.page)
                        windowShape
                            .fill(colorScheme == .dark ? Color.white : Color.black)
                            .opacity((colorScheme == .dark ? 0.10 : 0.08) * progress)
                    }
                    .clipShape(windowShape)
                    .offset(x: shift, y: sheetPush * sheetProgress)
                    .accessibilityHidden(sheetOpen)
                    .shadow(color: .black.opacity(0.16 * progress), radius: 18, x: -6)
                    .shadow(color: .black.opacity(0.16 * sheetProgress), radius: 18, y: -6)

                // A strip on the left edge pulls the window aside.
                if !showPanel && !sheetOpen {
                    Color.clear
                        .frame(width: 24)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(panelDrag(width: panelWidth, opening: true))
                }

                if let editorScope = feedEditorScope, editorScope == feedScope,
                   let snapshot = feedStore.visible(editorScope) {
                    FeedInstructionsSheet(saved: snapshot.preferences.instructions, onSave: { text in
                        feedStore.saveInstructions(text, scope: editorScope, connection: connection)
                    }, layout: editorLayout, isOpen: showFeedInstructions, editorFocus: $feedEditorFocused) {
                        showFeedInstructions = false
                    }
                    .id(editorScope.generation)
                    .frame(width: screen.width)
                    .offset(y: sheetTop - (sheetBlock + sheetTop + 12) * (1 - sheetProgress))
                    .allowsHitTesting(sheetOpen && showFeedInstructions)
                    .accessibilityHidden(!showFeedInstructions)
                }
            }
            .frame(width: screen.width, height: screen.height)
            // The pan belongs to the stationary composition, not a hit-test
            // overlay. It cannot cover the sidebar's buttons or scroll view.
            .gesture(SidebarDismissPan(enabled: showPanel && !sheetOpen) { pan in
                handleDismissal(pan, width: panelWidth)
            })
            // Cover the screen by a render-only offset, never by ignoring
            // the safe area: ignoring it zeroed the insets inside, which
            // collapsed the chat's bottom bar and floated the tab bar.
            .offset(x: -insets.leading, y: -insets.top)
#if DEBUG
            .onChange(of: panelWidth, initial: true) { _, _ in
                guard !sidebarPreviewApplied, panelWidth > 0,
                      let preview = Self.sidebarPreviewProgress else { return }
                sidebarPreviewApplied = true
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    showPanel = preview > 0
                    dragX = preview > 0 ? (preview - 1) * panelWidth : 0
                }
            }
#endif
        }
        .sensoryFeedback(.impact(weight: .light), trigger: tab)
        .onChange(of: showFeedInstructions) { _, open in
            if !open { feedEditorFocused = false }
            let transition = UUID()
            feedEditorTransition = transition
            // Exits run at roughly 0.7x the entrance. Once the exit
            // animation finishes, unmount the native text editor rather
            // than leaving an offscreen UIKit accessibility element alive.
            withAnimation(.spring(response: open ? 0.55 : 0.38, dampingFraction: open ? 0.78 : 0.84),
                          completionCriteria: .removed) {
                sheetProgress = open ? 1 : 0
            } completion: {
                guard !open, !showFeedInstructions, feedEditorTransition == transition else { return }
                feedEditorScope = nil
            }
        }
        .onChange(of: feedScope, initial: true) { _, current in
            if feedEditorScope != current {
                showFeedInstructions = false
                feedEditorScope = nil
            }
            if let discussion = feedDiscussion, discussion.scope != current {
                replyQuote = nil
                feedDiscussion = nil
            }
            if let context = goalContext, context.scope != current {
                replyQuote = nil
                goalContext = nil
            }
            RootView.personalization?.activate(current, connection: connection)
            feedStore.activate(current)
            ideaStore.activate(current)
            goalStore.activate(current)
            reconcileIdeas()
            // A verified enrollment is the user's opt-in to personalization. If a
            // previous build left the Feed or Ideas consent in its restricted
            // state, restore it so an already-paired device actually synchronizes
            // instead of showing "Personalization restricted" forever.
            if let scope = current, RootView.personalization?.serves(scope) == true {
                _ = feedStore.setConversationConsent(true, scope: scope, connection: connection)
                feedStore.useRecentConversations(scope: scope, connection: connection)
                _ = ideaStore.setConsent(true, scope: scope, connection: connection)
            }
        }
        .onChange(of: chat.outboxRevision) { _, _ in reconcileIdeas() }
        .onChange(of: presence.activities) { _, _ in reconcileIdeas() }
        .onChange(of: tab) { old, new in
            held = nil
            if old == .ideas && new != .ideas { ideaStore.clearContext() }
            if new == .feed, let scope = feedScope {
                feedStore.syncInstructionsToHost(scope: scope, connection: connection)
            }
            if new == .ideas { reconcileIdeas() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { ideaStore.clearContext() }
        }
        .onChange(of: replyQuote) { _, quote in
            if quote == nil { feedDiscussion = nil; goalContext = nil }
        }
        .onAppear {
            appMode.apply()
            // The former preference had no account/profile owner. Do not
            // import it into whichever profile happens to connect first.
            if !Self.offlineChromeFixture {
                UserDefaults.standard.removeObject(forKey: StorageKey.feedInstructions)
            }
        }
        .onChange(of: appMode) { _, mode in mode.apply() }
        .sheet(isPresented: $showSettings) {
            SettingsView(onOpenPendingChat: { tab = .chat }, ideaStore: ideaStore,
                         onPaired: { scope in
                // A verified pairing is the user's opt-in to personalization:
                // restore the Feed and Ideas consent gates to their on state so
                // the next open actually synchronizes instead of staying restricted.
                _ = feedStore.setConversationConsent(true, scope: scope, connection: connection)
                feedStore.useRecentConversations(scope: scope, connection: connection)
                _ = ideaStore.setConsent(true, scope: scope, connection: connection)
            })
        }
        .sheet(isPresented: $showConnectors) { ConnectorsView() }
        .sheet(isPresented: $showSkills) { SkillsView() }
        .sheet(isPresented: $showToolsets) { ToolsetsView() }
        .sheet(isPresented: $showUsage) { UsageView() }
        .sheet(item: $modelPresentation) { presentation in
            ConversationModelPicker(load: presentation.load, select: presentation.select)
        }
        .confirmationDialog("Compact this conversation?", isPresented: $confirmCompaction, titleVisibility: .visible) {
            if let target = compactTarget {
                Button("Compact Conversation") { Task { await compactChat(target) } }
            }
        } message: { Text("Hermes will summarize earlier context to make room for more conversation.") }
        .confirmationDialog("Archive this chat?", isPresented: $confirmArchive, titleVisibility: .visible) {
            if let target = actionTarget { Button("Archive Chat") { chat.archiveCurrentConversation(target) } }
        } message: { Text("This moves the current chat to your archive.") }
        .confirmationDialog("Delete this chat?", isPresented: $confirmDelete, titleVisibility: .visible) {
            if let target = actionTarget { Button("Delete Chat", role: .destructive) { chat.deleteCurrentConversation(target) } }
        } message: { Text("This permanently deletes the current chat on the Mac.") }
        .alert("Couldn't finish", isPresented: Binding(
            get: { chat.sessionNotice != nil }, set: { if !$0 { chat.sessionNotice = nil } }
        )) { Button("OK", role: .cancel) { chat.sessionNotice = nil } }
        message: { Text(chat.sessionNotice ?? "") }
        .alert("Chat Options", isPresented: $showControlNotice) {
            Button("OK", role: .cancel) {}
        } message: { Text(controlNotice) }
        // The system's zoom transition, out of the header portrait.
        .fullScreenCover(isPresented: $showProfile) {
            ProfileView(topInset: topSafeInset(), close: { showProfile = false }, onDiscuss: { prompt in
                showProfile = false
                tab = .chat
                if !prompt.isEmpty { composerDraft = prompt }
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    focusRequest += 1
                }
            }, onOpenApprovalChat: {
                showProfile = false
                tab = .chat
            })
            .navigationTransition(.zoom(sourceID: "profile", in: profileNS))
        }
        .sheet(item: $sourcesFor) { SourcesSheet(sources: $0.sources) }
        .sheet(item: $pickerFor) { message in
            EmojiPickerSheet { react(to: message, emoji: $0) }
        }
        .sheet(item: Binding(get: { chat.openConnectionOffer }, set: { _ in })) { offer in
            ConnectionOfferSheet(offer: offer)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(36)
        }
        .sheet(item: $selectFor) { SelectTextSheet(text: $0.text) }
        // Outermost, so every sheet and cover inherits the theme too.
        .environment(\.themeColor, chatTheme.color)
        .environmentObject(presence)
        .environmentObject(connection)
        .environmentObject(chat)
        .environmentObject(skillsStore)
        .environmentObject(connectorsStore)
        .environmentObject(toolsetsStore)
        .onChange(of: connection.server, initial: true) { _, server in
            NotificationService.shared.setActiveScope(NotificationScope(server: server))
        }
        .onChange(of: showPanel) { _, open in
            if open && !Self.nativeAcceptanceFixture { chat.refreshSessions() }
        }
        .onChange(of: connection.state) { _, newState in
            guard !Self.nativeAcceptanceFixture else { return }
            syncPresence()
            if newState == .connected { chat.attach() }
            else { chat.refreshSessions() }
            if newState == .disconnected || newState == .notConfigured || newState == .connecting { chat.detach() }
            if newState == .notConfigured { chat.dropAllBackground() }
            if case .failed = newState { chat.detach() }
        }
        .onChange(of: connection.server) { old, new in
            guard !Self.nativeAcceptanceFixture else { return }
            if HermesConnection.identityChanged(from: old, to: new) {
                chat.resetServerIdentity()
                presence.clearServerHistory()
                replyQuote = nil
                composerDraft = nil
                // The old single-file cache had no authenticated owner.
                try? FileManager.default.removeItem(at: Self.chatFileURL)
                if new != nil, connection.state == .connected { chat.attach() }
            }
            syncPresence()
        }
        .onChange(of: openRequests) { _, open in
            if presence.openRequests != open { presence.openRequests = open }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            AttachmentImages.shared.handleMemoryWarning()
        }
        .onChange(of: scenePhase) { _, phase in
            presence.isForegroundActive = (phase == .active)
            guard !Self.nativeAcceptanceFixture else { return }
            if phase == .background {
                presence.clearForegroundGrace()
                AttachmentImages.shared.handleBackgrounding()
                if let scope = feedScope {
                    feedStore.suspendAutomaticEdition(scope: scope, connection: connection)
                }
            }
            if phase == .active { AttachmentImages.shared.handleForegrounding() }
            if phase != .active {
                if dismissal != nil { settleDismissal(close: false) }
                persistMessages(force: true)
            } else {
                // Back in the app: catch up at once instead of
                // waiting on the heartbeat.
                Task {
                    await connection.resumeIfNeeded()
                    if connection.state == .connected && !chat.attached { chat.attach() }
                    // The conversation on screen has been looked at again:
                    // its own unread mark goes, no other conversation's.
                    if tab == .chat {
                        chat.markShownRead()
                        chat.foregroundResume()
                    }
                }
            }
        }
        .task { await configureChatAndConnect() }
        // The entire app, not just the Feed tab, checks due local editions
        // while foregrounded. No background task or paid host job is registered.
        .task(id: scenePhase) {
            guard scenePhase == .active, !Self.offlineChromeFixture else { return }
            while !Task.isCancelled {
                if let scope = feedScope, !showFeedInstructions {
                    feedStore.checkAutomaticEdition(scope: scope, connection: connection, mainKey: chat.mainKey)
                }
                do { try await Task.sleep(for: .seconds(30)) }
                catch { break }
            }
        }
    }

    /// Keep the view-builder expression small for older Xcode compilers.
    /// The existing chat callbacks, request cards and connection sequence are unchanged.
    @MainActor
    private func configureChatAndConnect() async {
#if DEBUG
        if Self.libraryAcceptanceFixture {
            let record = StoredHermesServer(address: "https://library-fixture.invalid",
                username: "fixture", password: "", installID: "library-fixture", version: nil,
                profile: "default")
            connection.configureForOutboxTest(record, connected: true)
            return
        }
        if Self.goalsAcceptanceFixture {
            let record = StoredHermesServer(address: "https://goals-fixture.invalid",
                username: "fixture", password: "", installID: "goals-fixture", version: nil,
                profile: "default")
            connection.configureForOutboxTest(record, connected: true)
            goalStore.activate(CocoSettingsScope(connection))
            return
        }
        if Self.ideasAcceptanceFixture {
            let record = StoredHermesServer(address: "https://ideas-fixture.invalid",
                username: "fixture", password: "", installID: "ideas-fixture", version: nil,
                profile: "default")
            connection.configureForOutboxTest(record, connected: true)
            if let scope = CocoSettingsScope(connection) {
                ideaStore.activate(scope)
                if CommandLine.arguments.contains("-ideasFixtureHistory"),
                   ideaStore.visible(scope)?.history.isEmpty == true {
                    let target = OutgoingTarget(server: record, session: "creative-fixture")
                    for (id, phase) in [("plan-week-v1", ActivityWork.Phase.complete),
                                        ("sort-notes-v1", ActivityWork.Phase.unknown)] {
                        if let idea = Idea.find(id) {
                            let run = UUID()
                            if ideaStore.reserve(idea, id: run, target: target, scope: scope, connection: connection) {
                                ideaStore.admission(run, saved: true, scope: scope, connection: connection)
                                ideaStore.reconcile(scope: scope, connection: connection, evidence: {
                                    $0.id == run ? (nil, phase) : (nil, nil)
                                })
                            }
                        }
                    }
                }
            }
            return
        }
        if Self.feedAcceptanceFixture {
            let record = StoredHermesServer(address: "https://feed-fixture.invalid",
                username: "fixture", password: "", installID: "feed-fixture", version: nil, profile: "default")
            connection.configureForOutboxTest(record, connected: true)
            if let scope = CocoSettingsScope(connection) {
                feedStore.activate(scope)
                if CommandLine.arguments.contains("-feedFixturePost") {
                    feedStore.seedAcceptancePost(scope: scope, connection: connection)
                }
            }
            return
        }
#endif
        chat.configure(connection: connection, presence: presence,
                       append: { message in
                           // The typing row shares the outgoing message's layout pass.
                           let arrival = Animation.timingCurve(0.4, 0, 0.2, 1, duration: message.isUser ? 0.22 : 0.28)
                           withAnimation(message.id == chat.streamingMessageID ? nil : arrival) {
                               messages = ConversationMerge.insert(message, into: messages, streamingID: chat.streamingMessageID)
                           }
                           persistMessages()
                       },
                       update: { id, mutate in
                           if let index = messages.firstIndex(where: { $0.id == id }) {
                               mutate(&messages[index])
                           }
                           persistMessages()
                       },
                       replaceAll: { messages = $0; persistMessages(force: true) },
                       remove: { id in messages.removeAll { $0.id == id }; persistMessages(force: true) },
                       provide: { messages })
        syncPresence()
        if connection.server != nil { await connection.connect() }
        syncPresence()
        if connection.state == .connected { chat.attach() }
    }

    /// Everything inside the window container.
    private func window(insets: EdgeInsets, progress: CGFloat, panelWidth: CGFloat) -> some View {
        NavigationStack {
            windowContent(insets: insets, progress: progress, panelWidth: panelWidth)
                .ignoresSafeArea(.container, edges: .top)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.hidden, for: .navigationBar)
                .toolbarVisibility(tab == .chat && held == nil ? .visible : .hidden, for: .navigationBar)
                .toolbar {
                    // The native navigation bar sits above custom chrome. Put both
                    // chat controls in that same bar so it can't swallow the sidebar tap.
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            haptic()
                            togglePanel()
                        } label: {
                            TwoStrokeMenuGlyph()
                                .frame(width: 22, height: 22)
                        }
                        .controlSize(.mini)
                        .accessibilityLabel("Menu")
#if DEBUG
                        .accessibilityValue(Text(dismissalProbeSummary))
#endif
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        ConversationMenu(controlsAvailable: conversationControlsAvailable, busy: compacting,
                                         changeModel: presentModelPicker, compact: {
                            guard let target = chat.controlTarget else { return }
                            compactTarget = target
                            confirmCompaction = true
                        }, newChat: { chat.startNewSession() },
                        manageAvailable: chat.conversationActionTarget != nil,
                        archive: { actionTarget = chat.conversationActionTarget; confirmArchive = actionTarget != nil },
                        delete: { actionTarget = chat.conversationActionTarget; confirmDelete = actionTarget != nil })
                    }
                }
        }
        .tint(.primary)
    }

    private var conversationControlsAvailable: Bool {
#if DEBUG
        if Self.offlineChromeFixture && CommandLine.arguments.contains("-modelPickerFixture") { return true }
#endif
        return chat.controlTarget != nil && !chat.isStreaming
    }

    private func presentModelPicker() {
#if DEBUG
        // The real RootView, menu and sheet, with only the host I/O replaced.
        if Self.offlineChromeFixture && CommandLine.arguments.contains("-modelPickerFixture") {
            modelPresentation = ConversationModelPresentation(load: {
                if CommandLine.arguments.contains("-modelPickerFixtureFailure") {
                    throw HermesChat.ControlFailure.catalogTimeout
                }
                try await Task.sleep(for: .seconds(20))
                throw HermesChat.ControlFailure.catalogTimeout
            }, select: { _, _, _ in throw HermesChat.ControlFailure.unavailable })
            return
        }
#endif
        // A menu action may arrive after a disconnect or conversation switch.
        // Present a real, dismissible page even then; never silently drop it.
        let owner = chat, target = owner.controlTarget
        modelPresentation = ConversationModelPresentation(load: {
            guard let target else { throw HermesChat.ControlFailure.changed }
            return try await owner.modelOptions(for: target)
        }, select: { model, provider, confirm in
            guard let target else { throw HermesChat.ControlFailure.changed }
            return try await owner.changeModel(in: target, model: model, provider: provider, confirm: confirm)
        })
    }

    private func compactChat(_ target: HermesChat.ControlTarget) async {
        guard !compacting else { return }
        compacting = true
        defer { compacting = false }
        do {
            switch try await chat.compactConversation(in: target) {
            case .changed: controlNotice = "Conversation compacted."
            case .noChange: controlNotice = "There was nothing to compact yet."
            case .deferred, .confirm: controlNotice = "The Mac hasn’t confirmed compaction."
            }
        } catch { controlNotice = (error as? LocalizedError)?.errorDescription ?? "Couldn’t compact this conversation." }
        guard chat.controlTarget == target else { return }
        showControlNotice = true
    }

    private func windowContent(insets: EdgeInsets, progress: CGFloat, panelWidth: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            // The system TabView draws the native floating glass bar.
            TabView(selection: $tab) {
                ForEach(AppTab.allCases) { item in
                    Tab(value: item) { page(item) } label: {
                        Image(uiImage: item.outlineImage)
                            .accessibilityLabel(item.title)
                    }
                }
            }
            .tint(.primary)

            TopChrome(tab: tab, profileNS: profileNS, avatarSize: avatarSize,
                      isActive: scenePhase == .active, showsSidebarButton: tab != .chat,
                      conversationID: headerConversationID, conversationTitle: headerConversationTitle,
                      otherApprovalCount: chat.parkedApprovalCount,
                      onFeedOptions: openFeedInstructions,
                      onMoreOptions: {
                          switch tab {
                          case .goals: goalsOptionsRequest = UUID()
                          case .library: libraryOptionsRequest = UUID()
                          default: break
                          }
                      },
                      onAvatar: { showProfile = true },
                      onMenu: togglePanel)
                .frame(maxWidth: .infinity, alignment: .top)
                .padding(.top, insets.top)

            // Depth: the conversation loses contrast as the sidebar opens.
            // Driven by the same progress as the slide, so it follows the
            // finger and returns to full contrast with the window; it never
            // takes a touch.
            Color.page
                .ignoresSafeArea(.container, edges: .bottom)
                .opacity(SidebarDepth.contrastWash(progress: progress,
                                                   increasedContrast: contrast == .increased))
                .allowsHitTesting(false)

            // Only the displaced conversation consumes a dismissal tap.
            // Keep this layer alive until the pan has actually ended.
            if showPanel || progress > 0.01 {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard dismissal == nil, showPanel else { return }
                        togglePanel()
                    }
            }

            // The feed sheet's dim is a permanent layer of this window,
            // driven by the same progress, so it can never lag the slide.
            Color.black
                .opacity(0.35 * sheetProgress.clamped(to: 0...1))
                .allowsHitTesting(sheetOpen)
                .onTapGesture {
                    // A first tap while editing only hides the keyboard.
                    // Never discard an unsaved draft just to dismiss it.
                    if feedEditorFocused { feedEditorFocused = false }
                    else { showFeedInstructions = false }
                }

            // Above everything, so composer and tab bar dim with the chat.
            if let held {
                HoldOverlay(message: held.message, frame: held.frame, topInset: insets.top,
                            onDismiss: { self.held = nil },
                            onReact: { react(to: held.message, emoji: $0) },
                            onMore: { pickerFor = held.message },
                            onReply: { reply(to: held.message.text) },
                            onSelect: { selectFor = held.message },
                            onSources: { sourcesFor = held.message })
                    .zIndex(60)
            }
        }
    }

    /// The connection's truth, translated into the two
    /// facts presence derives from.
    private func syncPresence() {
        presence.applyServer(configured: connection.server != nil, state: connection.state)
    }

    @ViewBuilder private func page(_ item: AppTab) -> some View {
        switch item {
        case .chat:
            ChatView(messages: $messages, scrolledUp: $chatScrolledUp, scrollTrigger: $scrollToBottom,
                     replyQuote: $replyQuote, draft: $composerDraft,
                     focusToken: focusRequest, heldID: held?.message.id,
                     onHold: { message, frame in
                         // Not while the panel or the feed sheet owns the screen.
                         guard !showPanel, !sheetOpen else { return }
                         haptic()
                         held = HeldMessage(message: message, frame: frame)
                     },
                     onReply: { reply(to: $0.text) },
                      preserveReplyOnRestore: { validFeedDiscussion() || validGoalContext() },
                      outgoingReplyText: { text in
                          if let context = goalContext {
                              guard validGoalContext() else {
                                  replyQuote = nil
                                  goalContext = nil
                                  return nil
                              }
                              return context.prompt(text)
                          }
                          guard feedDiscussion != nil else { return text }
                          guard validFeedDiscussion(), let quote = replyQuote else {
                              replyQuote = nil
                              feedDiscussion = nil
                              return nil
                          }
                          return FeedDiscussion.prompt(quote: quote, message: text)
                      })
        case .feed:
            FeedView(store: feedStore, scope: feedScope, isActive: tab == .feed,
                     onEditInstructions: openFeedInstructions,
                     onDiscuss: { post in
                guard let scope = feedScope, scope.isCurrent(connection),
                      let conversation = chat.shownID,
                      let verified = feedStore.verifiedPost(post.id, scope: scope) else { return }
                feedStore.recordDiscuss(verified.id, scope: scope, connection: connection)
                let target = FeedDiscussion(postID: verified.id, scope: scope, conversation: conversation)
                goalContext = nil
                feedDiscussion = target
                replyQuote = FeedDiscussion.quote(verified)
                tab = .chat
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    guard feedDiscussion == target, validFeedDiscussion(), tab == .chat else { return }
                    focusRequest += 1
                }
            }, onAction: { post in
                // Contextual action: stage the request in the composer with
                // the post as quoted context. Nothing sends until the
                // person reviews and sends it themselves.
                guard let scope = feedScope, scope.isCurrent(connection),
                      let conversation = chat.shownID,
                      let verified = feedStore.verifiedPost(post.id, scope: scope),
                      verified.contextualAction != nil else { return }
                let target = FeedDiscussion(postID: verified.id, scope: scope, conversation: conversation)
                goalContext = nil
                feedDiscussion = target
                replyQuote = FeedDiscussion.quote(verified)
                composerDraft = FeedDiscussion.actionDraft(verified)
                tab = .chat
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    guard feedDiscussion == target, validFeedDiscussion(), tab == .chat else { return }
                    focusRequest += 1
                }
            }, onOpenSource: { key in
                guard let scope = feedScope, scope.isCurrent(connection),
                      feedStore.contextCatalog.contains(where: { $0.id == key }) else { return }
                if feedDiscussion != nil || goalContext != nil {
                    replyQuote = nil
                    feedDiscussion = nil
                    goalContext = nil
                }
                chat.switchSession(to: key)
                tab = .chat
            })
        case .ideas:
            IdeasView(store: ideaStore, scope: feedScope, isActive: tab == .ideas && !showSettings, onRun: { idea, target in
                guard !Self.offlineChromeFixture, target.isCurrent(connection),
                      let outgoing = chat.ideaOutgoingTarget,
                      ideaStore.visibleIdeas(target).contains(idea) else { return false }
                let message = ChatMessage(isUser: true, text: "Let's do it!",
                                          idea: IdeaQuote(emoji: idea.emoji, title: idea.title, excerpt: idea.excerpt))
                guard ideaStore.reserve(idea, id: message.id, target: outgoing,
                                        scope: target, connection: connection) else { return false }
                // Persist the execution reservation before the outbox admission.
                // Force a distinct queued turn, never steer another task.
                let saved = chat.enqueueOutgoing(message, text: idea.prompt, attachments: [],
                                                 expectedTarget: outgoing, forceQueue: true,
                                                 curatedIdeaID: Idea.catalog.contains(idea) ? idea.id : nil)
                ideaStore.admission(message.id, saved: saved, scope: target, connection: connection)
                guard saved else { return false }
                feedDiscussion = nil
                goalContext = nil
                replyQuote = nil
                tab = .chat
                return true
            }, onStage: { draft in
                guard !Self.offlineChromeFixture, let scope = feedScope, scope.isCurrent(connection),
                      let conversation = chat.shownID else { return false }
                feedDiscussion = nil
                goalContext = nil
                replyQuote = nil
                composerDraft = draft
                tab = .chat
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    guard tab == .chat, chat.shownID == conversation else { return }
                    focusRequest += 1
                }
                return true
            }, onOpenExecution: { run in
                guard let scope = feedScope, scope.isCurrent(connection),
                      ideaStore.visible(scope)?.history.contains(run) == true,
                      chat.openIdeaConversation(run.target) else { return false }
                feedDiscussion = nil
                goalContext = nil
                replyQuote = nil
                tab = .chat
                return true
            })
        case .goals:
            GoalsView(store: goalStore, scope: feedScope, optionsRequest: goalsOptionsRequest, onDiscuss: { goal in
                stageGoalContext(goal: goal, kind: goal.kind, category: goal.category)
            }, onPlan: { kind, category in
                stageGoalContext(goal: nil, kind: kind, category: category)
            })
        case .library: LibraryView(optionsRequest: libraryOptionsRequest)
        }
    }

    // MARK: Actions

    private func reconcileIdeas() {
        guard let scope = feedScope, scope.isCurrent(connection) else { return }
        ideaStore.reconcile(scope: scope, connection: connection, evidence: { chat.ideaEvidence($0) })
    }

    private func stageGoalContext(goal: GoalItem?, kind: GoalKind, category: String) -> Bool {
        guard !Self.offlineChromeFixture, let scope = feedScope, scope.isCurrent(connection),
              let conversation = chat.shownID,
              let snapshot = goalStore.visible(scope),
              goal.map({ snapshot.items.contains($0) }) ?? true,
              GoalItem.validCategory(category) else { return false }
        let context = GoalChatContext(scope: scope, conversation: conversation, goal: goal,
                                      category: category, kind: kind)
        feedDiscussion = nil
        goalContext = context
        replyQuote = context.quote
        tab = .chat
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard goalContext == context, validGoalContext(), tab == .chat else { return }
            focusRequest += 1
        }
        return true
    }

    private func validGoalContext() -> Bool {
        guard let target = goalContext, target.scope.isCurrent(connection),
              chat.shownID == target.conversation, replyQuote == target.quote,
              let snapshot = goalStore.visible(target.scope) else { return false }
        return target.goal.map { snapshot.items.contains($0) } ?? true
    }

    private func validFeedDiscussion() -> Bool {
        guard let target = feedDiscussion,
              target.scope.isCurrent(connection), chat.shownID == target.conversation,
              let post = feedStore.verifiedPost(target.postID, scope: target.scope),
              replyQuote == FeedDiscussion.quote(post) else { return false }
        return true
    }

    private func reply(to text: String) {
        goalContext = nil
        feedDiscussion = nil
        replyQuote = text
        focusRequest += 1
    }

    private func openFeedInstructions() {
        guard let scope = feedScope, scope.isCurrent(connection), feedStore.visible(scope) != nil else { return }
        feedEditorScope = scope
        if showPanel { togglePanel() }
        showFeedInstructions = true
    }

    /// A reaction is context for the model, which may or may not answer
    /// it; the app never writes a reply on its behalf.
    private func react(to message: ChatMessage, emoji: String?) {
        guard let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            messages[index].userReaction = emoji
        }
        if emoji != nil { haptic(.medium) }
    }

    // Navigation callbacks request closure, not a toggle. A repeated
    // callback must not reopen a panel whose selection already closed it.
    private func closePanel() {
        guard showPanel else { return }
        togglePanel()
    }

    private func togglePanel() {
        if !showPanel { dismissKeyboard() }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            dismissal = nil
            showPanel.toggle()
            dragX = 0
        }
        haptic()
    }

    /// The finger drags the window: from the left edge to open, or the
    /// pushed-aside window back to close. Past 70 points it commits.
    private func panelDrag(width: CGFloat, opening: Bool) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                let range: ClosedRange<CGFloat> = opening ? 0...max(width, 0) : min(-width, 0)...0
                dragX = value.translation.width.clamped(to: range)
            }
            .onEnded { value in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    let travel = value.translation.width
                    if opening ? travel > 70 : travel < -70 { showPanel = opening }
                    dragX = 0
                }
            }
    }

    /// The recognizer reports cumulative translation in the fixed UIWindow
    /// coordinates. Capture the start exactly once, never from a later body
    /// evaluation. Settle only on release; reversal is not a new gesture.
    private func handleDismissal(_ pan: UIPanGestureRecognizer, width: CGFloat) {
        let coordinateView: UIView? = pan.view?.window ?? pan.view
        let translation = pan.translation(in: coordinateView).x
        switch pan.state {
        case .began:
            guard showPanel, !sheetOpen, dismissal == nil, width > 0 else { return }
            let start = SidebarDismissal(width: width, start: width + dragX)
#if DEBUG
            if Self.dismissalProbeEnabled { dismissalProbe.begin(width: width, origin: width + dragX) }
#endif
            dismissal = start
            updateDismissal(start, translation: translation)
        case .changed:
            guard let start = dismissal else { return }
            updateDismissal(start, translation: translation)
        case .ended:
            guard let start = dismissal else { return }
            // Apply the final sample before selecting a destination.
            updateDismissal(start, translation: translation)
            let velocity = pan.velocity(in: coordinateView).x
            let close = start.shouldClose(translation: translation, velocity: velocity)
#if DEBUG
            if Self.dismissalProbeEnabled && Self.offlineChromeFixture {
                Logger(subsystem: "Coco.NativeFixture", category: "sidebar").notice(
                    "pan ended travel=\(Double(translation), privacy: .public) velocity=\(Double(velocity), privacy: .public) close=\(close, privacy: .public)")
            }
#endif
            settleDismissal(close: close)
        case .cancelled, .failed:
            guard dismissal != nil else { return }
            settleDismissal(close: false)
        default: break
        }
    }

    private func updateDismissal(_ start: SidebarDismissal, translation: CGFloat) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dragX = start.displacement(translation: translation) - start.width
        }
#if DEBUG
        if Self.dismissalProbeEnabled {
            dismissalProbe.sample(translation: translation, displacement: start.width + dragX)
        }
#endif
    }

    private func settleDismissal(close: Bool) {
#if DEBUG
        if Self.dismissalProbeEnabled {
            dismissalProbeSummary = dismissalProbe.summary
            if Self.offlineChromeFixture {
                Logger(subsystem: "Coco.NativeFixture", category: "sidebar").notice(
                    "settle close=\(close, privacy: .public) offset=\(Double(dragX), privacy: .public) trace=\(dismissalProbeSummary, privacy: .public)")
            }
        }
#endif
        // One transaction for the destination and transient offset. No
        // snap to an endpoint followed by a second animation. Scale the
        // finite ease-out duration to the remaining travel so a mostly
        // completed drag finishes crisply at exact rest.
        let width = max(dismissal?.width ?? 0, 1)
        let current = (width + dragX).clamped(to: 0...width)
        let remaining = abs((close ? 0 : width) - current)
        let duration = max(0.08, min(0.15, 0.15 * Double(remaining / width)))
        withAnimation(reduceMotion ? nil : .easeOut(duration: duration)) {
            showPanel = !close
            dragX = 0
            dismissal = nil
        }
    }
}

/// The same UIKit gesture bridge pattern used by ReplyPan. The delegate
/// decides horizontal intent once, before the pan begins, so vertical scrolls
/// and ordinary taps remain native. No transparent full-screen touch view.
private struct SidebarDismissPan: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let action: (UIPanGestureRecognizer) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator(enabled: enabled)
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.cancelsTouchesInView = true
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        // Do not disable or replace an in-progress recognizer when the window
        // reaches zero displacement. Gate new touches, not an existing pan.
        context.coordinator.enabled = enabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        action(recognizer)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var enabled: Bool
        init(enabled: Bool) { self.enabled = enabled }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard enabled else { return false }
            // Leave text selection/editing to the native search field.
            var view = touch.view
            while let current = view, current !== gestureRecognizer.view {
                if current is UITextField || current is UITextView { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard enabled, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let coordinateView: UIView? = pan.view?.window ?? pan.view
            let v = pan.velocity(in: coordinateView)
            return SidebarDismissal.isHorizontal(x: v.x, y: v.y)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            // Same failure relationship as ReplyPan: a vertical scroll can
            // start as soon as our horizontal-only recognizer declines it.
            enabled && other is UIPanGestureRecognizer && other.view is UIScrollView
        }
    }
}

#if DEBUG
/// Test-only telemetry from real pan callbacks. It independently checks the
/// fixed-origin invariant using the actual offset assigned by RootView.
/// No observation or view invalidation occurs on individual samples.
private final class SidebarDismissalProbe {
    private var width: CGFloat = 0
    private var origin: CGFloat = 0
    private var samples = 0
    private var generation = 0
    private var maxError: CGFloat = 0

    func begin(width: CGFloat, origin: CGFloat) {
        generation += 1
        self.width = width
        self.origin = origin
        samples = 0
        maxError = 0
    }

    func sample(translation: CGFloat, displacement: CGFloat) {
        let expected = min(max(0, origin + translation), width)
        maxError = max(maxError, abs(displacement - expected))
        samples += 1
    }

    var summary: String { "\(generation)|\(samples)|\(Double(maxError))" }
}
#endif

// BEGIN SIDEBAR DISMISSAL MATH
/// Pure policy, shared by the production pan and regression tests. The
/// immutable origin is essential: UIKit translation is cumulative, not a delta.
struct SidebarDismissal: Equatable {
    let width: CGFloat
    let start: CGFloat

    init(width: CGFloat, start: CGFloat) {
        self.width = max(0, width)
        self.start = min(max(0, start), self.width)
    }

    static func isHorizontal(x: CGFloat, y: CGFloat) -> Bool {
        x.isFinite && y.isFinite && abs(x) > abs(y) * 1.5
    }

    func displacement(translation: CGFloat) -> CGFloat {
        guard translation.isFinite else { return start }
        return min(max(0, start + translation), width)
    }

    func shouldClose(translation: CGFloat, velocity: CGFloat) -> Bool {
        guard translation.isFinite, velocity.isFinite, width > 0 else { return false }
        // Short velocity projection, preserving the original 70-point travel
        // threshold. The projection is used only after the finger is lifted.
        let projected = displacement(translation: translation + velocity * 0.12)
        return width - projected > min(70, width / 2)
    }
}
// END SIDEBAR DISMISSAL MATH

/// The displaced conversation washes toward the adaptive canvas, not black.
enum SidebarDepth {
    static func contrastWash(progress: Double, increasedContrast: Bool) -> Double {
        guard progress.isFinite else { return 0 }
        let peak = 0.48 * (increasedContrast ? 0.5 : 1)
        return peak * min(max(progress, 0), 1)
    }
}
