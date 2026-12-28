import Testing
import UIKit
@testable import Hermes

private final class Counter: @unchecked Sendable { var value = 0 }

private func jpeg(_ width: CGFloat, _ height: CGFloat) -> Data {
    UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; return format
    }()).jpegData(withCompressionQuality: 0.8) { context in
        UIColor.orange.setFill()
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
}

private func scope(_ server: String = "server", _ profile: String = "profile", _ session: String = "session") -> AttachmentScope {
    AttachmentScope(server: server, profile: profile, session: session)
}

@MainActor
@Suite("Pictures in a conversation: what the host names, what is fetched, what is drawn")
struct PictureAttachmentTests {
    private let note = "[The user attached an image: shot.png]\n[Examine it with the vision_analyze tool using image_url: /tmp/shot.png]"

    @Test("An image note keeps the host's path beside its name; the words stay a bubble")
    func notePath() {
        let split = MessageAttachment.split("Look at this\n\n" + note)
        #expect(split.text == "Look at this")
        #expect(split.attachments.count == 1)
        #expect(split.attachments[0].kind == .image)
        #expect(split.attachments[0].name == "shot.png")
        #expect(split.attachments[0].path == "/tmp/shot.png")
    }

    @Test("A note without a path line still names the picture; its key is its own")
    func noteWithoutPath() {
        let split = MessageAttachment.split("[The user attached an image: shot.png]")
        #expect(split.attachments.count == 1 && split.attachments[0].name == "shot.png" && split.attachments[0].path.isEmpty)
        let key = split.attachments[0].imageKey
        #expect(key.hasPrefix(AttachmentImages.localPrefix))
        #expect(key == split.attachments[0].imageKey)
    }

    @Test("A path with spaces survives, and the closing bracket is not part of it")
    func pathWithSpaces() {
        let split = MessageAttachment.split("[The user attached an image: my shot.png]\n[Examine it with the vision_analyze tool using image_url: /tmp/my folder/my shot.png]")
        #expect(split.attachments.first?.path == "/tmp/my folder/my shot.png")
    }

    @Test("A history row carries the path through to the message and through the cache")
    func historyRow() throws {
        let message = try #require(HermesChat.chatMessage(from: ["role": "user", "content": "Look\n\n" + note, "messageId": "m9"]))
        #expect(message.text == "Look")
        #expect(message.attachments.first?.path == "/tmp/shot.png")
        let back = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message))
        #expect(back.attachments == message.attachments)
    }

    @Test("A host path is the key; the note's file text is not shown as the bubble")
    func keys() {
        let attachment = MessageAttachment.split(note).attachments[0]
        #expect(attachment.imageKey == "/tmp/shot.png")
    }

    // MARK: The data URL

    @Test("A base64 data URL gives its bytes back; other forms and junk do not crash")
    func dataURL() {
        let bytes = Data([1, 2, 3, 250])
        #expect(AttachmentImages.data(fromDataURL: "data:image/png;base64," + bytes.base64EncodedString()) == bytes)
        #expect(AttachmentImages.data(fromDataURL: "data:text/plain,hello%20there") == Data("hello there".utf8))
        #expect(AttachmentImages.data(fromDataURL: "not a data url") == nil)
        #expect(AttachmentImages.data(fromDataURL: "data:image/png;base64") == nil)
    }

    // MARK: Decoding and drawing size

    @Test("A large picture is decoded no larger than the cap, in its own proportions")
    func decodeShrinks() throws {
        let image = try #require(AttachmentImages.decode(jpeg(3200, 1600)))
        #expect(max(image.size.width, image.size.height) <= AttachmentImages.longestSide)
        #expect(abs(image.size.width / image.size.height - 2) < 0.02)
        let small = try #require(AttachmentImages.decode(jpeg(300, 200)))
        #expect(small.size == CGSize(width: 300, height: 200))
        #expect(AttachmentImages.decode(Data("not an image".utf8)) == nil)
    }

    @Test("A thumbnail is the picture's own shape inside the bounds, never enlarged")
    func thumbnailShape() {
        let wide = ImageAttachmentView.thumbnailSize(for: CGSize(width: 1600, height: 900))
        #expect(wide.width == ImageAttachmentView.widest && abs(wide.width / wide.height - 16.0 / 9.0) < 0.02)
        let tall = ImageAttachmentView.thumbnailSize(for: CGSize(width: 600, height: 1000))
        #expect(tall.height == ImageAttachmentView.tallest && abs(tall.width / tall.height - 0.6) < 0.02)
        #expect(ImageAttachmentView.thumbnailSize(for: CGSize(width: 64, height: 48)) == CGSize(width: 64, height: 48))
        let unknown = ImageAttachmentView.thumbnailSize(for: .zero)
        #expect(unknown.width > 0 && unknown.height > 0)
    }

    // MARK: Fetching

    @Test("Two views of one picture in one conversation cause one fetch, and later ones none")
    func fetchOnce() async throws {
        let images = AttachmentImages()
        let calls = Counter()
        let bytes = jpeg(400, 300)
        images.fetch = { _, _ in
            calls.value += 1
            try? await Task.sleep(for: .milliseconds(60))
            return bytes
        }
        let key = AttachmentKey(scope: scope(), identity: "/host/a.jpg")
        async let first = images.image(for: key)
        async let second = images.image(for: key)
        let (a, b) = await (first, second)
        #expect(a != nil && b != nil)
        #expect(calls.value == 1)
        #expect(await images.image(for: key) != nil)
        #expect(calls.value == 1)
        #expect(images.cached(key) != nil)
    }

    @Test("A failed fetch is not kept: the next look asks again")
    func failureIsRetried() async {
        let images = AttachmentImages()
        let calls = Counter()
        let key = AttachmentKey(scope: scope(), identity: "/host/missing.jpg")
        images.fetch = { _, _ in calls.value += 1; return nil }
        let first = await images.image(for: key)
        let second = await images.image(for: key)
        #expect(first == nil)
        #expect(second == nil)
        #expect(calls.value == 2)
        let bytes = jpeg(100, 100)
        images.fetch = { _, _ in calls.value += 1; return bytes }
        let third = await images.image(for: key)
        #expect(third != nil)
        #expect(calls.value == 3)
    }

    @Test("A picture this phone sent is there at once, under its own key, with no fetch")
    func sentPictureIsRemembered() async {
        let images = AttachmentImages()
        let calls = Counter()
        images.fetch = { _, _ in calls.value += 1; return nil }
        let key = AttachmentKey.local(AttachmentImages.localPrefix + "abc")
        #expect(await images.image(for: key) == nil)         // nothing remembered, and a local key is never fetched
        images.remember(jpeg(200, 100), for: key)
        #expect(await images.image(for: key) != nil)
        #expect(calls.value == 0)
    }

    @Test("Without a connection there is nothing to fetch with, and no crash")
    func noConnection() async {
        let images = AttachmentImages()
        #expect(await images.image(for: AttachmentKey(scope: scope(), identity: "/host/a.jpg")) == nil)
        #expect(await images.image(for: AttachmentKey(scope: scope(), identity: "")) == nil)
    }
}

@MainActor
@Suite("Attachment scopes: the same path belongs to one server, profile and session")
struct AttachmentScopeTests {
    @Test("Identical paths in different sessions return their own pictures")
    func differentSessions() async {
        let images = AttachmentImages()
        let calls = Counter()
        let first = jpeg(400, 300)
        let second = jpeg(300, 400)
        images.fetch = { scope, _ in
            calls.value += 1
            try? await Task.sleep(for: .milliseconds(30))
            return scope.session == "A" ? first : second
        }
        let keyA = AttachmentKey(scope: scope("server", "profile", "A"), identity: "/host/same.jpg")
        let keyB = AttachmentKey(scope: scope("server", "profile", "B"), identity: "/host/same.jpg")

        async let firstImage = images.image(for: keyA)
        try? await Task.sleep(for: .milliseconds(5))
        async let secondImage = images.image(for: keyB)
        let (a, b) = await (firstImage, secondImage)

        #expect(a?.size == CGSize(width: 400, height: 300))
        #expect(b?.size == CGSize(width: 300, height: 400))
        #expect(calls.value == 2)
        #expect(images.cached(keyA)?.size == CGSize(width: 400, height: 300))
        #expect(images.cached(keyB)?.size == CGSize(width: 300, height: 400))
    }

    @Test("Identical paths on another server or another profile stay separate")
    func differentServerAndProfile() async {
        let images = AttachmentImages()
        let serverB = jpeg(400, 300)
        let profileB = jpeg(300, 400)
        images.fetch = { scope, _ in
            switch (scope.server, scope.profile) {
            case ("s1", "p"): return jpeg(500, 250)
            case ("s2", "p"): return serverB
            default: return profileB
            }
        }
        let s1p = AttachmentKey(scope: scope("s1", "p", "k"), identity: "/host/a.jpg")
        let s2p = AttachmentKey(scope: scope("s2", "p", "k"), identity: "/host/a.jpg")
        let s1q = AttachmentKey(scope: scope("s1", "q", "k"), identity: "/host/a.jpg")

        #expect((await images.image(for: s1p))?.size == CGSize(width: 500, height: 250))
        #expect((await images.image(for: s2p))?.size == CGSize(width: 400, height: 300))
        #expect((await images.image(for: s1q))?.size == CGSize(width: 300, height: 400))
    }

    @Test("A late result from one conversation cannot fill another's entry")
    func lateResultStaysInItsScope() async {
        let images = AttachmentImages()
        let first = jpeg(400, 300)
        let second = jpeg(300, 400)
        images.fetch = { scope, _ in
            if scope.session == "slow" {
                try? await Task.sleep(for: .milliseconds(120))
                return first
            }
            try? await Task.sleep(for: .milliseconds(10))
            return second
        }
        let slow = AttachmentKey(scope: scope("server", "profile", "slow"), identity: "/host/same.jpg")
        let fast = AttachmentKey(scope: scope("server", "profile", "fast"), identity: "/host/same.jpg")

        async let slowImage = images.image(for: slow)
        try? await Task.sleep(for: .milliseconds(20))
        async let fastImage = images.image(for: fast)
        let (a, b) = await (slowImage, fastImage)

        #expect(b?.size == CGSize(width: 300, height: 400))
        #expect(a?.size == CGSize(width: 400, height: 300))
        #expect(images.cached(fast)?.size == CGSize(width: 300, height: 400))
        #expect(images.cached(slow)?.size == CGSize(width: 400, height: 300))
    }

    @Test("Concurrent requests inside one scope still share a single fetch")
    func concurrentSameScope() async {
        let images = AttachmentImages()
        let calls = Counter()
        images.fetch = { _, _ in
            calls.value += 1
            try? await Task.sleep(for: .milliseconds(60))
            return jpeg(400, 300)
        }
        let key = AttachmentKey(scope: scope(), identity: "/host/a.jpg")
        async let first = images.image(for: key)
        async let second = images.image(for: key)
        let (a, b) = await (first, second)
        #expect(a?.size == CGSize(width: 400, height: 300))
        #expect(b?.size == CGSize(width: 400, height: 300))
        #expect(calls.value == 1)
    }

    @Test("A failed fetch stays retryable under the same scoped key")
    func scopedFailureIsRetryable() async {
        let images = AttachmentImages()
        let calls = Counter()
        let key = AttachmentKey(scope: scope(), identity: "/host/missing.jpg")
        images.fetch = { _, _ in calls.value += 1; return nil }
        #expect(await images.image(for: key) == nil)
        #expect(await images.image(for: key) == nil)
        #expect(calls.value == 2)
        images.fetch = { _, _ in calls.value += 1; return jpeg(100, 100) }
        #expect(await images.image(for: key) != nil)
        #expect(calls.value == 3)
    }

    @Test("A locally sent picture keeps its own key when the host echoes a path")
    func localPictureKeepsItsKeyAfterEcho() throws {
        let local = ComposerAttachment(kind: .image, name: "photo.jpg", data: jpeg(200, 100), thumbnail: nil).shown
        let conversationScope = scope("server", "profile", "session")
        let before = local.displayKey(conversationScope)
        #expect(before == AttachmentKey.local(local.imageKey))
        #expect(before.scope == .local)

        // What the host echo produces: the same picture, now with a durable
        // path, while the phone's memory key stays with it.
        var echoed = local
        echoed.path = "/host/cache/photo.jpg"
        let after = echoed.displayKey(conversationScope)
        let fetch = echoed.fetchKey(conversationScope)
        #expect(after == before)                              // the bytes already shown are still found
        #expect(fetch.scope == conversationScope)
        #expect(fetch.identity == "/host/cache/photo.jpg")

        let images = AttachmentImages()
        images.remember(jpeg(200, 100), for: before)
        #expect(images.cached(after) != nil)
    }

    @Test("Host echo keeps the phone's key through the real merge")
    func hostEchoKeepsThePhoneKey() throws {
        let localAttachment = ComposerAttachment(kind: .image, name: "photo.jpg", data: jpeg(200, 100), thumbnail: nil).shown
        var local = ChatMessage(isUser: true, text: "Look")
        local.attachments = [localAttachment]
        var host = ChatMessage(isUser: true, text: "Look")
        host.serverID = "m1"
        host.attachments = [MessageAttachment(kind: .image, name: "photo.jpg",
                                             path: "/host/cache/photo.jpg",
                                             content: nil, tokens: nil, isPaste: false)]

        let merged = ConversationMerge.merge(current: [local], incoming: [host], streamingID: nil)
        let mergedAttachment = try #require(merged.first?.attachments.first)
        #expect(mergedAttachment.memoryKey == localAttachment.memoryKey)
        #expect(mergedAttachment.path == "/host/cache/photo.jpg")
        #expect(mergedAttachment.imageKey == "/host/cache/photo.jpg")
        #expect(mergedAttachment.memoryImageKey == localAttachment.memoryKey)
    }

    @Test("An inline picture is decoded once and cached as the very instance")
    func inlineDecodesOnce() {
        let images = AttachmentImages()
        let key = AttachmentKey.local("inline-1")
        let dataURL = "data:image/jpeg;base64," + jpeg(200, 100).base64EncodedString()
        let first = images.inlineImage(for: key, dataURL: dataURL)
        let second = images.inlineImage(for: key, dataURL: dataURL)
        #expect(first != nil && second != nil)
        #expect(first === second)
        #expect(images.cached(key) === first)
    }

    @Test("Files with the same path in different conversations are read separately")
    func filePreviewsAreScoped() async {
        let images = AttachmentImages()
        let calls = Counter()
        images.fetchFile = { scope, _ in
            calls.value += 1
            if scope.session == "A" {
                try? await Task.sleep(for: .milliseconds(100))
                return Data("A".utf8)
            }
            try? await Task.sleep(for: .milliseconds(10))
            return Data("B".utf8)
        }
        let keyA = AttachmentKey(scope: scope("server", "profile", "A"), identity: "/host/a.pdf")
        let keyB = AttachmentKey(scope: scope("server", "profile", "B"), identity: "/host/a.pdf")

        async let first = images.file(for: keyA)
        try? await Task.sleep(for: .milliseconds(20))
        async let second = images.file(for: keyB)
        let (a, b) = await (first, second)

        #expect(String(decoding: a!, as: UTF8.self) == "A")
        #expect(String(decoding: b!, as: UTF8.self) == "B")
        #expect(calls.value == 2)
    }

    @Test("A picture view reloads when its conversation scope changes, path unchanged")
    func pictureViewKeyIncludesScope() {
        let attachment = MessageAttachment(kind: .image, name: "a.jpg", path: "/host/a.jpg",
                                          content: nil, tokens: nil, isPaste: false)
        let old = ImageAttachmentView(attachment: attachment, scope: scope("server", "profile", "A"))
        let new = ImageAttachmentView(attachment: attachment, scope: scope("server", "profile", "B"))
        #expect(old.loadKey != new.loadKey)
    }

    @Test("A file preview reloads when its conversation scope changes, path unchanged")
    func filePreviewKeyIncludesScope() {
        let attachment = MessageAttachment(kind: .file, name: "a.pdf", path: "/host/a.pdf",
                                          content: nil, tokens: nil, isPaste: false)
        let old = AttachmentViewer(attachment: attachment, scope: scope("server", "profile", "A"))
        let new = AttachmentViewer(attachment: attachment, scope: scope("server", "profile", "B"))
        #expect(old.previewKey != new.previewKey)
    }
}

@MainActor
@Suite("A cached conversation never brings back an empty bubble")
struct CachedBlankRowTests {
    @Test func blankRowsAreDropped() {
        let cache = ConversationCache(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-\(UUID().uuidString)", isDirectory: true))
        let id = ConversationCache.id(server: "s", profile: "p", session: "k")
        var withCard = ChatMessage(isUser: true, text: "")
        withCard.attachments = MessageAttachment.split("@file:/a/plan.md").attachments
        let rows = [ChatMessage(isUser: true, text: "Hi"), ChatMessage(isUser: false, text: "\n \n"),
                    ChatMessage(isUser: false, text: ""), withCard, ChatMessage(isUser: false, text: "Hello")]
        cache.save(CachedConversation(messages: rows, reading: nil, draft: nil, savedAt: Date()), id: id)
        let back = cache.load(id)?.messages ?? []
        #expect(back.map(\.text) == ["Hi", "", "Hello"])
        #expect(back[1].attachments.count == 1)
    }
}

@MainActor
@Suite("Recoverable image cache trimming")
struct AttachmentMemoryPressureTests {
    @Test("Warning releases recoverable images without explicitly removing a local send preview")
    func warningPreservesLocalPreview() {
        let images = AttachmentImages()
        let local = AttachmentKey.local(AttachmentImages.localPrefix + "pending")
        let remote = AttachmentKey(scope: scope(), identity: "/host/preview.jpg")
        let bytes = jpeg(80, 80)
        images.remember(bytes, for: local)
        images.remember(bytes, for: remote)
        #expect(images.cached(local) != nil)
        #expect(images.cached(remote) != nil)
        images.handleMemoryWarning()
        #expect(images.cached(remote) == nil)
        #expect(images.cached(local) != nil)
    }

    @Test("Trimming removes the least recently used recoverable image first")
    func leastRecentlyUsed() throws {
        let images = AttachmentImages()
        let a = AttachmentKey(scope: scope(), identity: "/host/a.jpg")
        let b = AttachmentKey(scope: scope(), identity: "/host/b.jpg")
        let bytes = jpeg(80, 80)
        images.remember(bytes, for: a)
        images.remember(bytes, for: b)
        let newest = try #require(images.cached(a))
        images.trimRecoverableImages(to: AttachmentImages.cost(newest))
        #expect(images.cached(a) != nil)
        #expect(images.cached(b) == nil)
    }

    @Test("A recoverable image can be fetched again after trimming")
    func refetchAfterTrim() async {
        let images = AttachmentImages()
        let key = AttachmentKey(scope: scope(), identity: "/host/a.jpg")
        let bytes = jpeg(80, 80)
        let calls = Counter()
        images.fetch = { _, _ in calls.value += 1; return bytes }
        #expect(await images.image(for: key) != nil)
        images.handleMemoryWarning()
        #expect(images.cached(key) == nil)
        #expect(await images.image(for: key) != nil)
        #expect(calls.value == 2)
    }
}


@MainActor
@Suite("Adaptive image recovery")
struct AttachmentRecoveryTests {
    @Test("The recoverable budget follows available process memory within bounds")
    func adaptiveBudget() {
        #expect(AttachmentImages.recoverableBudget(availableBytes: 0) == 8 << 20)
        #expect(AttachmentImages.recoverableBudget(availableBytes: 128 << 20) == 16 << 20)
        #expect(AttachmentImages.recoverableBudget(availableBytes: 512 << 20) == 24 << 20)
    }

    @Test("Pending and transient HTTP failures retry; missing and refused files do not")
    func classification() {
        for status in [202, 408, 429, 500, 503, 599] {
            if case .retryable = AttachmentReadResult.failure(status: status) {} else { Issue.record("Expected retry for \(status)") }
        }
        if case .missing = AttachmentReadResult.failure(status: 404) {} else { Issue.record("404 must be missing") }
        for status in [400, 401, 403, 413, 415] {
            if case .unavailable = AttachmentReadResult.failure(status: status) {} else { Issue.record("Must not retry \(status)") }
        }
    }

    @Test("A pending read recovers on a later attempt and missing files stop immediately")
    func retryAndMissing() async {
        let images = AttachmentImages(availableMemory: { 128 << 20 })
        let calls = Counter()
        let key = AttachmentKey(scope: scope(), identity: "/host/recovery.jpg")
        let bytes = jpeg(80, 80)
        images.fetchResult = { _, _ in
            calls.value += 1
            return calls.value == 1 ? .retryable : .bytes(bytes)
        }
        #expect(await images.imageWithRecovery(for: key, delays: [.zero]) != nil)
        #expect(calls.value == 2)
        images.evict(key)
        images.fetchResult = { _, _ in calls.value += 1; return .missing }
        #expect(await images.imageWithRecovery(for: key, delays: [.zero, .zero]) == nil)
        #expect(calls.value == 3)
    }

    @Test("Recovery is bounded")
    func retryLimit() async {
        let images = AttachmentImages()
        let key = AttachmentKey(scope: scope(), identity: "/host/retry.jpg")
        let calls = Counter()
        images.fetchResult = { _, _ in calls.value += 1; return .retryable }
        #expect(await images.imageWithRecovery(for: key, delays: [.zero, .zero, .zero]) == nil)
        #expect(calls.value == 4)
    }

    @Test("Confirmed removal affects only its scoped image and cancels an outstanding read")
    func scopedEviction() async {
        let images = AttachmentImages(availableMemory: { 128 << 20 })
        let key = AttachmentKey(scope: scope("s", "p", "one"), identity: "/host/photo.jpg")
        let other = AttachmentKey(scope: scope("s", "p", "two"), identity: "/host/photo.jpg")
        let bytes = jpeg(80, 80)
        images.remember(bytes, for: other)
        let calls = Counter()
        images.fetchResult = { _, _ in
            calls.value += 1
            try? await Task.sleep(for: .milliseconds(50))
            return .bytes(bytes)
        }
        let read = Task { await images.imageWithRecovery(for: key, delays: [.zero]) }
        for _ in 0..<100 where calls.value == 0 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(calls.value == 1)
        images.evict(key)
        #expect(await read.value == nil)
        #expect(images.cached(key) == nil)
        #expect(images.cached(other) != nil)
    }
}


@MainActor
@Suite("Remote image freshness")
struct AttachmentFreshnessTests {
    @Test("Fresh previews reuse their verified cache; backgrounding forces a new host read")
    func revalidateAfterBackground() async {
        let images = AttachmentImages(availableMemory: { 128 << 20 })
        let key = AttachmentKey(scope: scope(), identity: "/host/preview.jpg")
        let bytes = jpeg(80, 80)
        let calls = Counter()
        images.fetchResult = { _, _ in
            calls.value += 1
            return calls.value == 1 ? .bytes(bytes) : .missing
        }
        #expect(await images.imageForPresentation(for: key, delays: []).image != nil)
        #expect(await images.imageForPresentation(for: key, delays: []).image != nil)
        #expect(calls.value == 1)
        images.handleBackgrounding()
        images.handleForegrounding()
        let result = await images.imageForPresentation(for: key, delays: [])
        if case .missing = result {} else { Issue.record("Expected a confirmed missing file") }
        #expect(calls.value == 2)
        #expect(images.cached(key) == nil)
    }

    @Test("A temporary revalidation failure does not erase a recoverable preview")
    func temporaryFailureKeepsPreview() async {
        let images = AttachmentImages(availableMemory: { 128 << 20 })
        let key = AttachmentKey(scope: scope(), identity: "/host/preview.jpg")
        let bytes = jpeg(80, 80)
        images.remember(bytes, for: key)
        images.fetchResult = { _, _ in .retryable }
        let result = await images.imageForPresentation(for: key, delays: [])
        if case .retryable = result {} else { Issue.record("Expected temporary failure") }
        #expect(images.cached(key) != nil)
    }

    @Test("Missing files invalidate only their own scope")
    func externalRemovalIsScoped() async {
        let images = AttachmentImages(availableMemory: { 128 << 20 })
        let a = AttachmentKey(scope: scope("s", "p", "one"), identity: "/host/a.jpg")
        let b = AttachmentKey(scope: scope("s", "p", "two"), identity: "/host/a.jpg")
        let bytes = jpeg(80, 80)
        images.remember(bytes, for: a)
        images.remember(bytes, for: b)
        images.fetchResult = { _, _ in .missing }
        let result = await images.imageForPresentation(for: a, delays: [])
        if case .missing = result {} else { Issue.record("Expected a confirmed missing file") }
        #expect(images.cached(a) == nil)
        #expect(images.cached(b) != nil)
    }
}
