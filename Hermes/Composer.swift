import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import Speech
import AVFoundation

// MARK: - Dictation

/// Turns microphone buffers into one loudness figure per slice of audio
/// time. The audio tap delivers about every 100 ms whatever size is asked
/// for, so bars are cut from the audio itself rather than from whenever a
/// buffer happens to arrive: the spacing is exact and short sounds survive.
/// Each figure is the loudest 20 ms in the slice, in dB below full scale.
/// Only ever touched from the audio callback.
final class LevelSlicer: @unchecked Sendable {
    private let seconds: Double
    private var sliceFrames = 0
    private var windowFrames = 0
    private var framesInSlice = 0
    private var framesInWindow = 0
    private var windowSum: Float = 0
    private var loudest: Float = 0

    init(seconds: Double = WaveformMeter.slice) { self.seconds = seconds }

    func feed(_ samples: UnsafePointer<Float>, count: Int, rate: Double) -> [Float] {
        if sliceFrames == 0 {
            sliceFrames = max(1, Int(rate * seconds))
            windowFrames = max(1, Int(rate * 0.02))
        }
        var done: [Float] = []
        for i in 0..<count {
            let s = samples[i]
            windowSum += s * s
            framesInWindow += 1
            if framesInWindow == windowFrames { closeWindow() }
            framesInSlice += 1
            if framesInSlice == sliceFrames {
                if framesInWindow >= windowFrames / 2 { closeWindow() }
                done.append(Self.decibels(rms: loudest))
                loudest = 0; framesInSlice = 0; windowSum = 0; framesInWindow = 0
            }
        }
        return done
    }

    private func closeWindow() {
        loudest = max(loudest, (windowSum / Float(max(1, framesInWindow))).squareRoot())
        windowSum = 0; framesInWindow = 0
    }

    nonisolated static func decibels(rms: Float) -> Float { 20 * log10(max(rms, 1e-7)) }
}

/// Maps decibels to a 0...1 bar height by how loud the room and the speaker
/// are right now, so a quiet phone and a loud voice both fill the bar and a
/// shout stands taller than a murmur. The quietest recent level (plus a few
/// dB) is the floor; the loudest recent level is the ceiling, which jumps up
/// at once and falls back slowly. Voice recognition runs in measurement
/// mode, which has no automatic gain, so the raw signal alone is far too
/// quiet to draw.
struct LevelNormalizer {
    /// The ceiling never comes closer than this to the floor, so room hiss
    /// is not stretched into speech.
    static let minSpan: Float = 16
    static let ceilingMax: Float = -6
    private(set) var ambient: Float = -60
    private(set) var ceiling: Float = -32
    var floor: Float { ambient + 4 }

    mutating func level(db: Float, dt: Float) -> Float {
        ambient = db < ambient ? db : min(db, ambient + 2 * dt)
        ambient = min(-40, max(-80, ambient))
        ceiling = max(db, ceiling - 6 * dt)
        ceiling = min(Self.ceilingMax, max(floor + Self.minSpan, ceiling))
        return min(1, max(0, (db - floor) / (ceiling - floor)))
    }
}

/// The rolling picture of the microphone's level, kept apart from the
/// dictation state so only the waveform redraws when it changes. One bar
/// per `slice` seconds of audio; a bar's place in the row is its index, so
/// the spacing never depends on timing.
@MainActor @Observable
final class WaveformMeter {
    /// Seconds of audio in one bar: about eight bars a second.
    nonisolated static let slice: Double = 0.12
    static let capacity = 64
    /// Newest last. `total` counts every bar ever added.
    private(set) var levels: [Float] = []
    private(set) var total = 0
    @ObservationIgnored private var normalizer = LevelNormalizer()
    @ObservationIgnored private var eased: Float = 0

    func add(decibels: [Float]) {
        for db in decibels {
            let level = normalizer.level(db: db, dt: Float(Self.slice))
            // A word lands at once; the bar settles back gently.
            eased = max(level, eased * 0.6)
            levels.append(eased)
            total += 1
        }
        if levels.count > Self.capacity { levels.removeFirst(levels.count - Self.capacity) }
    }

    func reset() { levels = []; total = 0; normalizer = LevelNormalizer(); eased = 0 }
}

/// Live dictation through the Speech framework (on-device where the
/// recogniser supports it). Partial results stream into the field.
@MainActor @Observable
final class Dictation {
    enum Phase: Equatable { case idle, recording, processing }
    private(set) var phase: Phase = .idle
    var isRecording: Bool { phase == .recording }
    private(set) var startedAt: Date?
    @ObservationIgnored let meter = WaveformMeter()
    /// Set when dictation cannot start, with the reason in
    /// words, so the composer can say so instead of the mic
    /// silently doing nothing.
    var problem: Problem?

    enum Problem: Identifiable {
        case denied, unavailable
        var id: Self { self }
    }
    // Lazy, so creating the view (which happens on every parent update)
    // never allocates an audio engine until dictation is actually used.
    @ObservationIgnored private lazy var recognizer = SFSpeechRecognizer()
    @ObservationIgnored private lazy var audio = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var starting = false
    @ObservationIgnored private var tapInstalled = false
    @ObservationIgnored private var audioSessionActive = false
    /// A late callback from an earlier recording must never write into
    /// the field again: only the current generation's results count.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var base = ""
    @ObservationIgnored private var target: Binding<String>?
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var processingTimeout: Task<Void, Never>?

    #if DEBUG
    /// Shows the recording state without a microphone (UI harness only).
    func previewRecording() { phase = .recording; startedAt = Date() }
    #endif

    func toggle(into text: Binding<String>) {
        if isRecording { finish() }
        else if phase == .idle {
            let expected = generation
            Task { await start(into: text, expectedGeneration: expected) }
        }
    }

    /// Stops listening but lets the recogniser deliver what it already
    /// heard: the field keeps the transcript, nothing is sent.
    func finish() {
        if phase == .idle { generation += 1; return }
        guard phase == .recording else { return }
        stopCapture()
        phase = .processing
        request?.endAudio()
        request = nil
        let current = generation
        processingTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            guard let self, generation == current, phase == .processing else { return }
            complete()
        }
    }

    /// Waits until a finishing recording has settled, so a send right
    /// after Stop carries the final words.
    func settle() async {
        if phase == .recording { finish() }
        guard phase == .processing else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Drops the recording and puts the field back as it was.
    func discard() {
        guard phase != .idle else { return }
        let restore = base, field = target
        stop()
        field?.wrappedValue = restore
    }

    /// An immediate stop: the transcript so far stays, late results are ignored.
    func stop() {
        // Also invalidate a scheduled start or a pending permission prompt.
        generation += 1
        guard phase != .idle || request != nil || audioSessionActive || tapInstalled else { return }
        stopCapture()
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        complete()
    }

    private func stopCapture() {
        guard tapInstalled else { return }
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
        tapInstalled = false
    }

    /// The recording is over: release the session and wake any send waiting on it.
    private func complete() {
        generation += 1
        stopCapture()
        processingTimeout?.cancel(); processingTimeout = nil
        task?.cancel(); task = nil
        request = nil
        phase = .idle
        startedAt = nil
        target = nil
        if audioSessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioSessionActive = false
        }
        let ready = waiters; waiters = []
        ready.forEach { $0.resume() }
    }

    private func start(into text: Binding<String>, expectedGeneration: Int) async {
        guard !starting, phase == .idle, generation == expectedGeneration, !Task.isCancelled else { return }
        starting = true
        defer { starting = false }
        // Ask first, record after: starting before the user answers the
        // permission prompts made the first dictation fail silently.
        let authorized = await Self.authorize()
        guard generation == expectedGeneration, !Task.isCancelled else { return }
        guard authorized else { problem = .denied; return }
        guard let recognizer, recognizer.isAvailable else { problem = .unavailable; return }

        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            audioSessionActive = true
        } catch { return }

        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        // No input (a simulator without a mic): installing a tap would trap.
        guard format.sampleRate > 0, format.channelCount > 0 else { complete(); return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // Sentences, commas and question marks come from the recogniser,
        // not from him saying "comma".
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        meter.reset()
        input.installTap(onBus: 0, bufferSize: 1024, format: format,
                         block: Self.feed(request, levels: { [meter] decibels in
                             Task { @MainActor in meter.add(decibels: decibels) }
                         }))
        tapInstalled = true
        audio.prepare()
        do { try audio.start() } catch {
            complete()
            return
        }
        self.request = request
        generation += 1
        let current = generation
        phase = .recording
        startedAt = Date()
        base = text.wrappedValue
        target = text

        let base = self.base
        let separator = base.isEmpty || base.last?.isWhitespace == true ? "" : " "
        task = recognizer.recognitionTask(with: request, resultHandler: Self.onResult { [weak self] transcript, finished in
            guard let self, generation == current else { return }
            if let transcript { text.wrappedValue = base + separator + transcript }
            if finished { complete() }
        })
    }

    // The audio and recognition callbacks run off the main thread, so
    // they are built outside the main actor and hop back explicitly.

    /// Appends each buffer to the recogniser and cuts the same audio into
    /// bars: the waveform shows the real signal, not a simulation.
    private nonisolated static func feed(_ request: SFSpeechAudioBufferRecognitionRequest,
                                         levels: @escaping @Sendable ([Float]) -> Void) -> AVAudioNodeTapBlock {
        let slicer = LevelSlicer()
        return { buffer, _ in
            request.append(buffer)
            guard let samples = buffer.floatChannelData?[0] else { return }
            let decibels = slicer.feed(samples, count: Int(buffer.frameLength), rate: buffer.format.sampleRate)
            if !decibels.isEmpty { levels(decibels) }
        }
    }

    private nonisolated static func onResult(
        _ sink: @escaping @MainActor (String?, Bool) -> Void
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            let transcript = result?.bestTranscription.formattedString
            let finished = error != nil || (result?.isFinal ?? false)
            Task { @MainActor in sink(transcript, finished) }
        }
    }

    private nonisolated static func authorize() async -> Bool {
        // Ask only when undecided: a second request after a
        // refusal never shows a prompt, it just returns denied.
        var speech = SFSpeechRecognizer.authorizationStatus()
        if speech == .notDetermined {
            speech = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
        }
        guard speech == .authorized else { return false }
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }
}

// MARK: - Composer

struct Composer: View {
    @Binding var replyQuote: String?
    @Binding var draft: String?
    var focusToken = 0
    var placeholder = "Message"
    var onEdit: ((String) -> Void)?
    /// A reply is streaming: the primary slot offers Stop while nothing is
    /// typed to send, as the reference design's does.
    var isStreaming = false
    var onStop: (() -> Void)?
    /// Owned by the captured conversation, not this mounted view.
    @Binding var attachments: [ComposerAttachment]
    var canAttach: Bool
    let isCurrent: () -> Bool
    let onSend: (String, [ComposerAttachment]) -> Bool
    @Environment(\.themeColor) private var themeColor
    @State private var active = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var pickingPhotos = false
    @State private var pickingFiles = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var attachProblem: String?
    @State private var importTask: Task<Void, Never>?
    @State private var importID = UUID()
    @State private var restoredText: String?

    @State private var text = ""
    @FocusState private var focused: Bool
    @State private var dictation = Dictation()
    @State private var sendCount = 0
    @State private var sendSettlementID: UUID?
    private var hasSendableDraft: Bool {
        ComposerDraftPolicy.hasContent(text: text, attachmentCount: attachments.count)
    }
    // The quote stays readable on the banner while it animates out.
    @State private var lastQuote = ""
    // Two clocks (see body): `bannerShown` is what the layout outside
    // sees and changes in one step; `bannerProgress` (0...1) is what is
    // drawn, and the only thing that animates.
    @State private var bannerShown = false
    @State private var bannerProgress: CGFloat = 0
    /// The banner block's natural height, its bottom gap included.
    @State private var bannerH: CGFloat = 66

    var body: some View {
        // With the keyboard up on a device, every build whose banner
        // close ANIMATED the composer's laid-out height (and so the
        // List's bottom inset) painted a black box behind it. So the
        // height the List sees cuts instantly, and only the drawing
        // animates: the glass overflows its frame and settles back.
        //
        // One layout for every state, never rebuilt, so the field keeps
        // its focus (and the keyboard) across line breaks and banners.
        ReservedHeightLayout(visible: bannerProgress * bannerH,
                             reserved: bannerShown ? bannerH : 0) {
            VStack(spacing: 0) {
                // Flexible: takes exactly the height the layout hands
                // down each frame. The banner keeps its natural height
                // and is squashed to fit, anchored on the typing row.
                Color.clear
                    .frame(minHeight: 0, maxHeight: .infinity)
                    .overlay(alignment: .bottom) { banner }
                if !attachments.isEmpty { ComposerAttachmentStrip(items: $attachments) }
                if importTask != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Preparing attachments…").font(.caption)
                        Spacer()
                        Button("Cancel") { cancelImport() }.font(.caption)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                }
                if dictation.phase != .idle {
                    RecordingPanel(dictation: dictation, text: text,
                                   onDiscard: { haptic(); dictation.discard() },
                                   onStop: { haptic(); dictation.finish() },
                                   onSend: { haptic(); sendAfterSettling() })
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .bottom)))
                } else {
                    HStack(alignment: .bottom, spacing: 8) {
                        Menu {
                            Button { pickingPhotos = true } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
                            Button { pickingFiles = true } label: { Label("Files", systemImage: "folder") }
                        } label: {
                            Image(systemName: "plus").font(.title3).foregroundStyle(.primary).frame(width: 40, height: 40)
                        }
                        .accessibilityLabel("Add")
                        .accessibilityIdentifier("composer-add")
                        .disabled(importTask != nil || !canAttach)
                        .accessibilityHint(canAttach ? "Attach files or photos" : "Open a conversation first")
                        field
                        // Always there, like the original: Apple's dictation.
                        iconButton(dictation.isRecording ? "stop.circle.fill" : "mic",
                                   label: dictation.isRecording ? "Stop dictation" : "Dictate",
                                   tint: dictation.isRecording ? .red : .primary) {
                            haptic()
                            dictation.toggle(into: $text)
                        }
                        primaryAction
                    }
                }
            }
            .animation(.spring(response: 0.32, dampingFraction: 0.86), value: dictation.phase)
            .animation(.ui, value: hasSendableDraft)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .glass(in: RoundedRectangle(cornerRadius: 26))
        }
        .sensoryFeedback(.impact(weight: .light), trigger: sendCount)
        .onChange(of: focusToken) { _, _ in focused = true }
        .onChange(of: draft) { _, _ in takeDraft() }
        .onChange(of: text) { old, new in
            guard active, isCurrent() else { return }
            onEdit?(new)
            // A restored draft is not a new paste. Ordinary keystrokes
            // also need no whole-string character-array diff.
            if let restoredText {
                self.restoredText = nil
                if new == restoredText { return }
            }
            if dictation.phase == .idle,
               new.utf8.count - old.utf8.count >= ComposerAttachment.pasteThreshold,
               let chunk = ComposerAttachment.inserted(old: old, new: new),
               chunk.count >= ComposerAttachment.pasteThreshold {
                let item = ComposerAttachment.paste(chunk)
                if appendAttachment(item) {
                    // Persist the remaining text synchronously with the
                    // accepted paste card, before a possible chat switch.
                    onEdit?(old)
                    text = old
                }
            }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoItems, maxSelectionCount: 6, matching: .images)
        .onChange(of: photoItems) { _, items in loadPhotos(items) }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            loadFiles(result)
        }
        .alert("Couldn't attach", isPresented: Binding(get: { attachProblem != nil }, set: { if !$0 { attachProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(attachProblem ?? "") }
        .onChange(of: replyQuote) { _, quote in
            if let quote { lastQuote = MarkdownParser.replyPreview(quote) }
            setBanner(quote != nil)
        }
        .onAppear {
            active = true
            // Rebuilt on every entry to the Chat tab, so a quote attached
            // elsewhere (Feed Discuss) is already set and onChange never fires.
            if let replyQuote {
                lastQuote = MarkdownParser.replyPreview(replyQuote)
                setBanner(true)
            }
            takeDraft()
        }
        .onDisappear {
            active = false
            sendSettlementID = nil
            cancelImport()
            dictation.stop()
        }
        .onChange(of: scenePhase) { _, phase in
            // The microphone does not outlive the screen: what was heard stays.
            if phase != .active { dictation.finish() }
        }
        .alert(dictationTitle,
               isPresented: Binding(get: { dictation.problem != nil },
                                    set: { if !$0 { dictation.problem = nil } })) {
            if dictation.problem == .denied {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("Not now", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(dictationMessage)
        }
    }


    /// One 40 x 36 slot after the microphone (the reference design's primary action slot):
    /// Send when there is text, Stop while a reply streams and there is
    /// none, each fading in and out over 150 ms.
    private var primaryAction: some View {
        let showSend = hasSendableDraft
        let showStop = isStreaming && !showSend
        return ZStack {
            if showSend {
                iconButton("arrow.up.circle.fill", label: "Send", font: .title, action: send)
                    .disabled(importTask != nil || sendSettlementID != nil)
                    .transition(.opacity)
            }
            if showStop {
                Button {
                    haptic()
                    onStop?()
                } label: {
                    // The stop glyph: a 24-unit rounded square
                    // (18 across, corner 3) in a 36 circle, 8 of padding.
                    Circle().fill(themeColor)
                        .frame(width: 36, height: 36)
                        .overlay {
                            RoundedRectangle(cornerRadius: 2.5)
                                .fill(ChatTheme.onColor)
                                .frame(width: 14, height: 14)
                        }
                        .frame(width: 40, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop Hermes")
                .accessibilityIdentifier("stop-button")
                .transition(.opacity)
            }
        }
        .frame(minWidth: showSend || showStop ? 40 : 0, minHeight: 36)
        .animation(.easeInOut(duration: 0.15), value: showSend)
        .animation(.easeInOut(duration: 0.15), value: showStop)
    }

    private var banner: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Replying to Hermes")
                    .font(.system(size: 15, weight: .semibold))
                Text(lastQuote)
                    .font(.system(size: 17))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { replyQuote = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel reply")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
        .padding(.bottom, 6)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(height - bannerH) > 0.5 { bannerH = height }
        }
        // Paint only: the squash and the fade never touch layout.
        .scaleEffect(x: 1, y: max(bannerProgress, 0.001), anchor: .bottom)
        .opacity(bannerProgress)
        .allowsHitTesting(bannerShown)
        .accessibilityHidden(!bannerShown)
    }

    /// Return makes a new line; sending is the arrow's job. Five lines,
    /// then the field scrolls inside the box.
    private var field: some View {
        // fixedSize: the field's ideal height is its
        // content (one to five lines), whatever height the
        // layout below proposes when measuring. Without it,
        // the zero-height measurement clamped the field to
        // one line and the box never grew while typing.
        TextField(placeholder, text: $text, axis: .vertical)
            .focused($focused)
            .accessibilityIdentifier("composer-message-field")
            .lineLimit(1...5)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 7)
    }

    private func iconButton(_ icon: String, label: String, font: Font = .title3,
                            tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(font)
                .foregroundStyle(tint)
                .frame(width: 40, height: 40)
        }
        .accessibilityLabel(label)
    }

    /// The laid-out height changes first, alone and unanimated, so the
    /// List's inset never animates; the drawn progress then animates in
    /// a separate update, so the two never share a transaction.
    private func setBanner(_ show: Bool) {
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { bannerShown = show }
        Task { @MainActor in
            // Read the state as it is now: a reopen during a close (or
            // the reverse) just retargets the running spring.
            let open = bannerShown
            withAnimation(open ? .spring(response: 0.32, dampingFraction: 0.8)
                               : .spring(response: 0.26, dampingFraction: 0.86)) {
                bannerProgress = open ? 1 : 0
            }
        }
    }

    private var dictationTitle: String {
        dictation.problem == .denied ? "Allow dictation" : "Dictation isn't available"
    }

    private var dictationMessage: String {
        dictation.problem == .denied
            ? "Hermes needs the microphone and speech recognition to turn your voice into text. You can allow both in Settings."
            : "Speech recognition for your language isn't ready on this iPhone. Try again in a moment."
    }

    @discardableResult
    private func appendAttachment(_ item: ComposerAttachment) -> Bool {
        guard active, isCurrent() else { return false }
        guard canAttach else {
            attachProblem = "Open a conversation before attaching content. Your text has not been cleared."
            return false
        }
        let bytes = attachments.reduce(0) { $0 + $1.data.count }
        guard AttachmentImportBudget.permits(existingCount: attachments.count, existingBytes: bytes,
                                             additionalBytes: item.data.count) else {
            attachProblem = "Attachments are limited to 8 MB each, 48 MB total and 12 items. Your existing draft is unchanged."
            return false
        }
        withAnimation(.ui) { attachments.append(item) }
        // The binding can reject a stale composer or a full shared budget.
        // Do not turn a rejected paste into a lost draft.
        guard attachments.contains(where: { $0.id == item.id }) else {
            attachProblem = "The attachment could not be kept. Drafts share a 48 MB, 24-item limit; remove an attachment from another draft or reopen the conversation."
            return false
        }
        return true
    }

    private func cancelImport() {
        importID = UUID()
        importTask?.cancel()
        importTask = nil
    }

    private func loadPhotos(_ items: [PhotosPickerItem]) {
        guard active, isCurrent(), canAttach, !items.isEmpty else { return }
        photoItems = []
        guard importTask == nil else { return }
        let id = UUID()
        importID = id
        importTask = Task { @MainActor in
            defer { if importID == id { importTask = nil } }
            for (n, item) in items.enumerated() {
                guard active, isCurrent(), importID == id, !Task.isCancelled else { return }
                do {
                    guard let photo = try await item.loadTransferable(type: ComposerPhotoImport.self) else {
                        attachProblem = "A photo couldn't be read."; continue
                    }
                    guard active, isCurrent(), importID == id, !Task.isCancelled else { return }
                    // Downsample before JPEG encoding. Never decode the entire
                    // camera-resolution image just to create a small upload.
                    let worker = Task.detached(priority: .userInitiated) { () -> ComposerAttachment? in
                        guard !Task.isCancelled,
                              let image = AttachmentImages.decode(photo.data, longestSide: 2400,
                                  maximumEncodedBytes: AttachmentImportBudget.photoSourceLimit),
                              let jpeg = image.jpegData(compressionQuality: 0.85),
                              jpeg.count <= AttachmentImportBudget.fileLimit,
                              !Task.isCancelled else { return nil }
                        return ComposerAttachment(kind: .image, name: "photo-\(n + 1).jpg", data: jpeg,
                            thumbnail: AttachmentImages.decode(jpeg, longestSide: ComposerAttachmentTileMetrics.thumbnailSide))
                    }
                    let attachment = await withTaskCancellationHandler {
                        await worker.value
                    } onCancel: { worker.cancel() }
                    guard active, isCurrent(), importID == id, !Task.isCancelled else { return }
                    guard let attachment else { attachProblem = "A photo was too large or could not be decoded."; continue }
                    if !appendAttachment(attachment) { return }
                } catch {
                    guard active, isCurrent(), importID == id, !Task.isCancelled else { return }
                    attachProblem = "A photo could not be imported within the size limit."
                }
            }
        }
    }

    private func loadFiles(_ result: Result<[URL], Error>) {
        guard active, isCurrent(), canAttach, case .success(let urls) = result, !urls.isEmpty, importTask == nil else { return }
        let id = UUID()
        importID = id
        importTask = Task { @MainActor in
            defer { if importID == id { importTask = nil } }
            for url in urls {
                guard active, isCurrent(), importID == id, !Task.isCancelled else { return }
                let worker = Task.detached(priority: .userInitiated) { () throws -> ComposerAttachment in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let data = try AttachmentImportBudget.read(url, limit: AttachmentImportBudget.fileLimit)
                    let imageTypes: Set<String> = ["jpg", "jpeg", "png", "heic", "gif"]
                    if imageTypes.contains(url.pathExtension.lowercased()),
                       let thumbnail = AttachmentImages.decode(data, longestSide: ComposerAttachmentTileMetrics.thumbnailSide) {
                        return ComposerAttachment(kind: .image, name: url.lastPathComponent, data: data, thumbnail: thumbnail)
                    }
                    return ComposerAttachment(kind: .file, name: url.lastPathComponent, data: data)
                }
                do {
                    let attachment = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: { worker.cancel() }
                    guard active, isCurrent(), importID == id, !Task.isCancelled else { return }
                    if !appendAttachment(attachment) { return }
                } catch {
                    guard active, isCurrent(), importID == id, !Task.isCancelled else { return }
                    attachProblem = "\(url.lastPathComponent) could not be read within the 8 MB limit."
                }
            }
        }
    }

    private func takeDraft() {
        guard active, isCurrent(), let draft else { return }
        if text != draft {
            restoredText = draft
            text = draft
        }
        self.draft = nil
        if !draft.isEmpty { focused = true }
    }

    /// Send while still listening: the last words are waited for, then the
    /// message goes once.
    private func sendAfterSettling() {
        guard active, isCurrent(), sendSettlementID == nil, importTask == nil else { return }
        let id = UUID()
        sendSettlementID = id
        Task { @MainActor in
            await dictation.settle()
            guard sendSettlementID == id else { return }
            sendSettlementID = nil
            send()
        }
    }

    private func send() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, isCurrent(), importTask == nil, sendSettlementID == nil, hasSendableDraft else { return }
        dictation.stop()
        guard onSend(trimmed, attachments) else { return }
        sendCount += 1
        text = ""
        // The chat cleared the scoped bytes only after durable admission.
        focused = false
    }
}

/// Lets the outside world see one height while the child is drawn at
/// another. `visible` (animatable) is the banner height drawn this
/// frame; `reserved` (not animatable) is the banner height reported
/// outward, so the reported size never animates.
///
/// Every height is computed here from those two values, never read back
/// from an animating child: SwiftUI reports a child's FINAL size to a
/// layout while the child's own animation runs. The child's banner slot
/// is flexible, so its base height is measured by proposing zero height.
struct ReservedHeightLayout: Layout {
    var visible: CGFloat
    var reserved: CGFloat

    var animatableData: CGFloat {
        get { visible }
        set { visible = newValue }
    }

    private func base(_ width: CGFloat?, _ subviews: Subviews) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: 0)) ?? .zero
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = base(proposal.width, subviews)
        return CGSize(width: size.width, height: size.height + reserved)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let drawn = base(bounds.width, subviews).height + max(0, visible)
        child.place(at: CGPoint(x: bounds.minX, y: bounds.maxY),
                    anchor: .bottomLeading,
                    proposal: ProposedViewSize(width: bounds.width, height: drawn))
    }
}
