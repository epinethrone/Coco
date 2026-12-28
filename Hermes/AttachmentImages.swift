import SwiftUI
import UIKit
import ImageIO
import os

/// One conversation's attachment namespace: the server, the profile and
/// the runtime session a host path belongs to. The same path in two
/// conversations is two different attachments, so it never shares a cache
/// entry or an in-flight request.
struct AttachmentScope: Hashable, Equatable {
    let server: String
    let profile: String
    let session: String
    let username: String?
    let installID: String?

    init(server: String, profile: String, session: String, username: String? = nil, installID: String? = nil) {
        self.server = server
        self.profile = profile
        self.session = session
        self.username = username
        self.installID = installID
    }

    /// Pictures this phone made have no host path and no server. Their
    /// identity is the message's own uuid, so they stay separate from
    /// every host path and from every conversation.
    static let local = AttachmentScope(server: "", profile: "", session: "")
}

/// The cache and request identity for one attachment in one scope.
struct AttachmentKey: Hashable, Equatable {
    let scope: AttachmentScope
    let identity: String

    /// Length-prefixed so no component can collide with a separator.
    var cacheKey: String {
        [scope.server, scope.profile, scope.session, scope.username ?? "", scope.installID ?? "", identity]
            .map { "\($0.count):\($0)" }
            .joined(separator: "|")
    }

    static func local(_ identity: String) -> AttachmentKey {
        AttachmentKey(scope: .local, identity: identity)
    }
}

/// Keep transient reads distinct from missing or refused files.
enum AttachmentReadResult: Sendable {
    case bytes(Data)
    case retryable
    case missing
    case unavailable

    static func failure(status: Int) -> Self {
        switch status {
        case 202, 408, 429, 500...599: return .retryable
        case 404: return .missing
        default: return .unavailable
        }
    }

    var data: Data? {
        if case .bytes(let data) = self { return data }
        return nil
    }
}

enum AttachmentImageResult {
    case image(UIImage)
    case retryable
    case missing
    case unavailable

    var image: UIImage? {
        if case .image(let image) = self { return image }
        return nil
    }
}

/// The pictures a transcript refers to. What this phone sent is remembered
/// as it leaves, so its own message shows at once; every other picture is
/// fetched from the host by the route the Desktop client reads transcript
/// images with (`/api/fs/read-data-url`), once, and kept.
@MainActor
final class AttachmentImages {
    static let shared = AttachmentImages()

    /// Reads the bytes behind a host path in one scope. The scope travels
    /// with the request and is captured before any await, so a later
    /// conversation switch cannot retarget it.
    var fetch: ((AttachmentScope, String) async -> Data?)?
    var fetchResult: ((AttachmentScope, String) async -> AttachmentReadResult)?

    /// Reads any file (not just a picture) by the same route, for previews.
    var fetchFile: ((AttachmentScope, String) async -> Data?)?

    private let cache = NSCache<NSString, UIImage>()
    // Least recently used first. Track only host-backed entries that can
    // be fetched again; local-only send previews are not explicit trim targets.
    private var recoverableKeys: [AttachmentKey] = []
    private var verifiedAt: [AttachmentKey: Date] = [:]
    nonisolated static let validationInterval: TimeInterval = 60
    private struct Read {
        let token: UUID
        let task: Task<AttachmentImageResult, Never>
    }
    private var inflight: [AttachmentKey: Read] = [:]
    private var recoveries: [AttachmentKey: Set<UUID>] = [:]
    private var generation = UUID()
    private let availableMemory: () -> UInt64
    private var backgrounded = false

    func purge() {
        generation = UUID()
        inflight.values.forEach { $0.task.cancel() }
        inflight.removeAll()
        recoveries.removeAll()
        cache.removeAllObjects()
        recoverableKeys.removeAll()
        verifiedAt.removeAll()
    }

    /// Release recoverable decoded images without interrupting uploads,
    /// active reads, or changing the identity generation. NSCache can still
    /// evict any entry itself; this is not a process-wide memory bound.
    func trimRecoverableImages(to byteLimit: Int) {
        var retained = 0
        var costs: [AttachmentKey: Int] = [:]
        recoverableKeys.removeAll { key in
            guard let image = cache.object(forKey: key.cacheKey as NSString) else { return true }
            let cost = Self.cost(image)
            costs[key] = cost
            retained += cost
            return false
        }
        while retained > max(0, byteLimit), let key = recoverableKeys.first {
            recoverableKeys.removeFirst()
            cache.removeObject(forKey: key.cacheKey as NSString)
            retained -= costs[key] ?? 0
        }
        // Metadata must not grow beyond the retained recoverable cache.
        verifiedAt = verifiedAt.filter { recoverableKeys.contains($0.key) }
    }

    func handleMemoryWarning() {
        trimRecoverableImages(to: 0)
    }

    func handleBackgrounding() {
        backgrounded = true
        verifiedAt.removeAll()
        trimRecoverableImages(to: recoverableBudget)
    }

    func handleForegrounding() {
        backgrounded = false
        trimRecoverableImages(to: recoverableBudget)
    }

    /// Bound recoverable previews to one eighth of current process memory
    /// headroom, within 8–24 MiB. The outer advisory cap remains intact.
    nonisolated static func recoverableBudget(availableBytes: UInt64) -> Int {
        Int(min(UInt64(24 << 20), max(UInt64(8 << 20), availableBytes / 8)))
    }

    private var recoverableBudget: Int {
        let foreground = Self.recoverableBudget(availableBytes: availableMemory())
        return backgrounded ? foreground / 4 : foreground
    }

    private func removeCached(_ key: AttachmentKey) {
        cache.removeObject(forKey: key.cacheKey as NSString)
        recoverableKeys.removeAll { $0 == key }
        verifiedAt.removeValue(forKey: key)
    }

    /// Only call after confirmed removal in the same authenticated scope.
    /// Late responses cannot resurrect an evicted entry.
    func evict(_ key: AttachmentKey) {
        guard key.scope != .local else { return }
        inflight.removeValue(forKey: key)?.task.cancel()
        recoveries.removeValue(forKey: key)
        removeCached(key)
    }

    /// The longest side a picture is kept at. A 12 MP photo decodes to about
    /// 48 MB; at this size it is a few, and still sharp full screen.
    nonisolated static let longestSide: CGFloat = 1600

    /// NSCache limits are advisory. This caps the useful picture cache
    /// without pretending the runtime cannot use more memory elsewhere.
    nonisolated static let costLimit = 64 << 20
    nonisolated static let maximumConcurrentImages = 3
    nonisolated static let maximumSourcePixels = 100_000_000

    init(availableMemory: @escaping () -> UInt64 = { UInt64(os_proc_available_memory()) }) {
        self.availableMemory = availableMemory
        cache.countLimit = 40
        cache.totalCostLimit = Self.costLimit
    }

    /// Estimated decoded bytes for a picture: its pixel dimensions at the
    /// image scale, four bytes per channel slot. NSCache uses this only to
    /// decide when the cost limit is reached.
    nonisolated static func cost(_ image: UIImage) -> Int {
        let pixels = (image.size.width * image.scale) * (image.size.height * image.scale)
        return max(1, Int(pixels.rounded()) * 4)
    }

    /// Stores an already-decoded picture, so a caller that decoded it does
    /// not pay for a second decode.
    func remember(_ image: UIImage, for key: AttachmentKey) {
        let recoverable = key.scope != .local && !key.identity.isEmpty && !key.identity.hasPrefix(Self.localPrefix)
        // Do not downscale a displayed image merely to retain it in memory.
        let budget = recoverableBudget
        if recoverable && Self.cost(image) > budget / 2 {
            removeCached(key)
            trimRecoverableImages(to: budget)
            return
        }
        cache.setObject(image, forKey: key.cacheKey as NSString, cost: Self.cost(image))
        recoverableKeys.removeAll { $0 == key || cache.object(forKey: $0.cacheKey as NSString) == nil }
        if recoverable, cache.object(forKey: key.cacheKey as NSString) != nil {
            recoverableKeys.append(key)
        }
        trimRecoverableImages(to: budget)
    }

    func remember(_ data: Data, for key: AttachmentKey) {
        guard cached(key) == nil, let image = Self.decode(data) else { return }
        remember(image, for: key)
    }

    func cached(_ key: AttachmentKey) -> UIImage? {
        let image = cache.object(forKey: key.cacheKey as NSString)
        if let index = recoverableKeys.firstIndex(of: key) {
            recoverableKeys.remove(at: index)
            if image != nil { recoverableKeys.append(key) }
            else { verifiedAt.removeValue(forKey: key) }
        }
        return image
    }

    /// Decodes an inline picture once and keeps that instance. A second
    /// look for the same key returns the same object, never a re-decode.
    func inlineImage(for key: AttachmentKey, dataURL: String) -> UIImage? {
        if let hit = cached(key) { return hit }
        guard let data = Self.data(fromDataURL: dataURL),
              let image = Self.decode(data) else { return nil }
        remember(image, for: key)
        return image
    }

    /// The bytes behind a file in one scope. The scope is part of the key
    /// and is passed to the fetch unchanged.
    func file(for key: AttachmentKey) async -> Data? {
        guard let fetchFile else { return nil }
        return await fetchFile(key.scope, key.identity)
    }

    /// One attempt, preserving the existing single-fetch API and test seam.
    func image(for key: AttachmentKey) async -> UIImage? {
        await imageWithRecovery(for: key, delays: [])
    }

    /// Visible views opt in to delayed recovery. Attempts release their
    /// download slot while waiting. Scope reset or eviction stops recovery.
    func imageWithRecovery(for key: AttachmentKey,
                           delays: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]) async -> UIImage? {
        await recoverImage(for: key, delays: delays, requireFresh: false).image
    }

    /// Revalidate remote previews on presentation when their last successful
    /// read is stale. Backgrounding invalidates freshness. No polling or
    /// remote deletion operation is necessary.
    func imageForPresentation(for key: AttachmentKey,
                              delays: [Duration] = [.seconds(2), .seconds(5), .seconds(10)]) async -> AttachmentImageResult {
        await recoverImage(for: key, delays: delays, requireFresh: true)
    }

    private func usableCached(_ key: AttachmentKey, requireFresh: Bool) -> UIImage? {
        guard let hit = cached(key) else { return nil }
        guard requireFresh, key.scope != .local else { return hit }
        guard let checked = verifiedAt[key],
              Date().timeIntervalSince(checked) >= 0,
              Date().timeIntervalSince(checked) < Self.validationInterval else { return nil }
        return hit
    }

    private func recoverImage(for key: AttachmentKey, delays: [Duration],
                              requireFresh: Bool) async -> AttachmentImageResult {
        let started = generation
        let token = UUID()
        recoveries[key, default: []].insert(token)
        defer {
            recoveries[key]?.remove(token)
            if recoveries[key]?.isEmpty == true { recoveries.removeValue(forKey: key) }
        }
        var attempt = 0
        while generation == started, recoveries[key]?.contains(token) == true, !Task.isCancelled {
            let result = await readImage(for: key, recoveryToken: token, requireFresh: requireFresh)
            guard generation == started, recoveries[key]?.contains(token) == true, !Task.isCancelled else { return .unavailable }
            switch result {
            case .image, .missing, .unavailable: return result
            case .retryable:
                guard attempt < delays.count else { return .retryable }
                let delay = delays[attempt]
                attempt += 1
                do { try await Task.sleep(for: delay) } catch { return .unavailable }
            }
        }
        return .unavailable
    }

    private func readImage(for key: AttachmentKey, recoveryToken: UUID,
                           requireFresh: Bool) async -> AttachmentImageResult {
        guard recoveries[key]?.contains(recoveryToken) == true, !Task.isCancelled else { return .unavailable }
        if let hit = usableCached(key, requireFresh: requireFresh) { return .image(hit) }
        guard !key.identity.isEmpty, !key.identity.hasPrefix(Self.localPrefix),
              fetchResult != nil || fetch != nil else { return .unavailable }
        let started = generation
        while generation == started, recoveries[key]?.contains(recoveryToken) == true, !Task.isCancelled {
            if let hit = usableCached(key, requireFresh: requireFresh) { return .image(hit) }
            if let running = inflight[key] {
                let result = await running.task.value
                return generation == started && !Task.isCancelled && !running.task.isCancelled ? result : .unavailable
            }
            if inflight.count >= Self.maximumConcurrentImages, let running = inflight.values.first {
                _ = await running.task.value
                continue
            }
            let scope = key.scope, identity = key.identity
            let token = UUID()
            let task = Task { @MainActor [weak self] () -> AttachmentImageResult in
                guard let self else { return .unavailable }
                defer {
                    if self.inflight[key]?.token == token { self.inflight[key] = nil }
                }
                guard self.generation == started, !Task.isCancelled else { return .unavailable }
                let outcome: AttachmentReadResult
                if let fetchResult = self.fetchResult {
                    outcome = await fetchResult(scope, identity)
                } else if let fetch = self.fetch, let data = await fetch(scope, identity) {
                    outcome = .bytes(data)
                } else {
                    outcome = .unavailable
                }
                guard self.generation == started, self.inflight[key]?.token == token,
                      !Task.isCancelled else { return .unavailable }
                switch outcome {
                case .missing:
                    self.removeCached(key)
                    return .missing
                case .unavailable: return .unavailable
                case .retryable: return .retryable
                case .bytes(let data):
                    let worker = Task.detached(priority: .userInitiated) { Self.decode(data) }
                    let image = await withTaskCancellationHandler {
                        await worker.value
                    } onCancel: { worker.cancel() }
                    guard self.generation == started, self.inflight[key]?.token == token,
                          !Task.isCancelled, let image else { return .unavailable }
                    self.remember(image, for: key)
                    if self.recoverableKeys.contains(key) { self.verifiedAt[key] = Date() }
                    return .image(image)
                }
            }
            inflight[key] = Read(token: token, task: task)
            let result = await task.value
            return generation == started && !Task.isCancelled && !task.isCancelled ? result : .unavailable
        }
        return .unavailable
    }

    nonisolated static let localPrefix = "local:"

    /// Decodes and shrinks in one pass, turning the picture upright as it goes.
    nonisolated static func safeDimensions(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maximumSourcePixels / height
    }

    nonisolated static func decode(_ data: Data, longestSide: CGFloat = AttachmentImages.longestSide,
                                   maximumEncodedBytes: Int = 18_000_000) -> UIImage? {
        guard !Task.isCancelled, longestSide > 0, longestSide <= 2400,
              data.count <= maximumEncodedBytes,
              let source = CGImageSourceCreateWithData(data as CFData,
                  [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              safeDimensions(width: width, height: height) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longestSide,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              !Task.isCancelled else { return nil }
        return UIImage(cgImage: cg)
    }

    /// The bytes inside a `data:` URL, whatever the media type.
    nonisolated static func data(fromDataURL url: String) -> Data? {
        guard url.utf8.count <= 24_000_000, url.hasPrefix("data:"), let comma = url.firstIndex(of: ",") else { return nil }
        let header = url[url.startIndex ..< comma]
        let body = String(url[url.index(after: comma)...])
        if header.hasSuffix(";base64") { return Data(base64Encoded: body, options: .ignoreUnknownCharacters) }
        return body.removingPercentEncoding?.data(using: .utf8)
    }
}

extension MessageAttachment {
    /// What the picture is looked up by: the host's path, or for a message
    /// this phone has only just sent, a key of its own.
    var imageKey: String { path.isEmpty ? AttachmentImages.localPrefix + id.uuidString : path }

    /// The key the bytes this phone sent are cached under. It stays valid
    /// after the host echoes a durable path, so the picture the person saw
    /// is not replaced by a failed fetch of the same bytes.
    var memoryImageKey: String { memoryKey ?? imageKey }

    /// The key for the bytes the person already sees: their own upload
    /// while the host has not echoed a path, otherwise the host path.
    func displayKey(_ scope: AttachmentScope) -> AttachmentKey {
        AttachmentKey(scope: scope.scoping(memoryImageKey), identity: memoryImageKey)
    }

    /// The key to fetch: the host's durable path once the echo supplies
    /// one, so the fetched bytes are cached where the transcript looks.
    func fetchKey(_ scope: AttachmentScope) -> AttachmentKey {
        AttachmentKey(scope: scope.scoping(imageKey), identity: imageKey)
    }
}

private extension AttachmentScope {
    /// Local pictures keep their own namespace; host paths use this one.
    func scoping(_ identity: String) -> AttachmentScope {
        identity.hasPrefix(AttachmentImages.localPrefix) ? .local : self
    }
}

// MARK: - The picture in the conversation

/// An image attachment, drawn as the picture itself. Tapping it opens it full screen.
struct ImageAttachmentView: View {
    let attachment: MessageAttachment
    let scope: AttachmentScope
    @State private var image: UIImage?
    @State private var failed = false
    @State private var viewing = false
    @State private var retryCount = 0
    @State private var missing = false
    @State private var presentedKey: String?
    @Environment(\.scenePhase) private var scenePhase

    /// The bound of a thumbnail, and the box shown while it loads.
    static let widest: CGFloat = 260
    static let tallest: CGFloat = 320

    var body: some View {
        Button { if image != nil { viewing = true } else if failed { retry() } } label: { content }
            .buttonStyle(.plain)
            .task(id: loadKey + ":\(retryCount):\(scenePhase == .active)") {
                if scenePhase == .active { await load() }
            }
            .fullScreenCover(isPresented: $viewing) {
                if let image { ImageViewer(image: image, title: attachment.title) }
            }
            .accessibilityLabel("Image, \(attachment.title)")
            .accessibilityHint(image != nil ? "Opens the picture" : failed ? "Tries again" : "")
            .accessibilityAddTraits(.isImage)
    }

    /// The picture's own shape, as large as the bounds allow. The frame is
    /// the picture, not a box with the picture centred in it, so the corners
    /// and the edge it hangs from are the picture's.
    static func thumbnailSize(for size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: widest * 0.75, height: widest * 0.56) }
        // Never larger than the picture itself: a small one stays small and crisp.
        let scale = min(1, widest / size.width, tallest / size.height)
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    @ViewBuilder private var content: some View {
        if let image {
            let size = Self.thumbnailSize(for: image.size)
            Image(uiImage: image)
                .resizable()
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius))
                .contentShape(RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius))
        } else if failed {
            HStack(spacing: 12) {
                Image(systemName: "photo.badge.exclamationmark").font(.system(size: 18)).foregroundStyle(.secondary).frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.title).font(.system(size: 15, weight: .medium)).lineLimit(1)
                    Text(missing ? "File no longer available" : attachment.path.isEmpty ? "Image unavailable" : "Couldn't load. Tap to retry")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: 300, alignment: .leading)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius))
        } else {
            RoundedRectangle(cornerRadius: BubbleMetrics.cornerRadius)
                .fill(Color.surface)
                .frame(width: Self.widest * 0.75, height: Self.widest * 0.56)
                .overlay { ProgressView() }
        }
    }

    /// The picture is looked up by the bytes this phone sent when it has
    /// them, and by the host's path once the echo supplies one. Changing
    /// either, or the conversation's scope, reloads.
    private var displayKey: AttachmentKey { attachment.displayKey(scope) }
    private var fetchKey: AttachmentKey { attachment.fetchKey(scope) }
    var loadKey: String { "\(displayKey.cacheKey)\u{0}\(fetchKey.cacheKey)" }

    private func load() async {
        let key = loadKey
        if presentedKey != key {
            image = nil
            missing = false
            presentedKey = key
        }
        failed = false
        let images = AttachmentImages.shared
        // Keep a valid local send preview or an existing rendered image while
        // checking the host. A confirmed missing file overrides this fallback;
        // a transient read failure does not erase it.
        if !missing {
            if let hit = images.cached(fetchKey) ?? images.cached(displayKey) { image = hit }
            else if let inline = attachment.inlineData,
                    let decoded = images.inlineImage(for: displayKey, dataURL: inline) { image = decoded }
        }
        guard !attachment.path.isEmpty else { failed = image == nil; return }
        let result = await images.imageForPresentation(for: fetchKey)
        guard !Task.isCancelled, presentedKey == key else { return }
        withAnimation(.easeOut(duration: 0.2)) {
            switch result {
            case .image(let loaded):
                image = loaded
                missing = false
            case .missing:
                viewing = false
                image = nil
                missing = true
            case .retryable, .unavailable:
                break
            }
            failed = image == nil
        }
    }

    private func retry() { retryCount += 1 }
}

// MARK: - Full screen

/// The picture on black: pinch to zoom, double tap to jump in and out, drag
/// down to leave. Share sits beside Done.
struct ImageViewer: View {
    let image: UIImage
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var settled: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var dragStart: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .offset(offset)
                .opacity(scale == 1 ? 1 - min(abs(offset.height) / 600, 0.5) : 1)
                .gesture(magnify)
                .simultaneousGesture(drag)
                .onTapGesture(count: 2) { toggle() }
                .accessibilityLabel(title)
        }
        .overlay(alignment: .top) {
            HStack {
                Button("Done") { dismiss() }
                Spacer()
                ShareLink(item: Image(uiImage: image), preview: SharePreview(title, image: Image(uiImage: image)))
            }
            .font(.body.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .statusBarHidden()
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { scale = max(1, min(settled * $0.magnification, 6)) }
            .onEnded { _ in
                settled = scale
                if scale <= 1.01 { reset() }
            }
    }

    private var drag: some Gesture {
        DragGesture()
            .onChanged { value in
                if scale == 1 {
                    offset = CGSize(width: 0, height: max(value.translation.height, -40))
                } else {
                    offset = CGSize(width: dragStart.width + value.translation.width,
                                    height: dragStart.height + value.translation.height)
                }
            }
            .onEnded { value in
                if scale == 1 {
                    if value.translation.height > 120 { dismiss() } else { withAnimation(.spring(duration: 0.3)) { offset = .zero } }
                } else {
                    dragStart = offset
                }
            }
    }

    private func toggle() {
        withAnimation(.spring(duration: 0.3)) {
            if scale > 1 { reset() } else { scale = 2.5; settled = 2.5 }
        }
    }

    private func reset() {
        scale = 1; settled = 1; offset = .zero; dragStart = .zero
    }
}
