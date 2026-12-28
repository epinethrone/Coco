import Foundation
import Testing
@testable import Hermes

@Suite("Architectural regression guards", .serialized)
@MainActor
struct ArchitecturalGuardTests {
    private func fixtureServer(address: String = "https://arch-guard.invalid",
                               profile: String = "default") -> StoredHermesServer {
        StoredHermesServer(
            address: address,
            username: "fixture",
            password: "",
            installID: "arch-guard-install",
            version: nil,
            profile: profile
        )
    }

    private func makeTemporaryCache() -> ConversationCache {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("coco-arch-guard-" + UUID().uuidString, isDirectory: true)
        return ConversationCache(directory: dir)
    }

    @Test("Offline fixture connection fences Keychain, heartbeat, and all host network entry points")
    func offlineFixtureConnectionFencesNetworkAndKeychain() async throws {
        let connection = HermesConnection(loadSavedServer: true, offlineFixture: true)
        #expect(connection.state == .notConfigured)
        #expect(connection.server == nil)

        #expect(throws: Error.self) {
            try connection.save(address: "https://example.invalid", username: "user", password: "secret")
        }
        #expect(!connection.setProfile("work"))
        #expect(!connection.removeServer())

        let record = fixtureServer()
        connection.configureForOutboxTest(record, connected: false)
        #expect(connection.state == .disconnected)

        await connection.connect()
        #expect(connection.state == .disconnected)
        await connection.resumeIfNeeded()
        #expect(connection.state == .disconnected)

        let base = try #require(URL(string: record.address))
        await #expect(throws: Error.self) {
            _ = try await connection.probe(base: base)
        }
        await #expect(throws: Error.self) {
            _ = try await connection.signedRequest(path: "api/status")
        }
        await #expect(throws: Error.self) {
            _ = try await connection.wsTicket()
        }
        await #expect(throws: Error.self) {
            try await connection.restartGateway()
        }
    }

    @Test("switchForLayoutTest updates storedKey and runtimeID before restoring the target conversation cache")
    func switchForLayoutTestSetsKeyBeforeRestoringCache() throws {
        let disk = makeTemporaryCache()
        defer { try? FileManager.default.removeItem(at: disk.directory) }

        let record = fixtureServer()
        let owner = ConversationOwner(record)
        let connection = HermesConnection(loadSavedServer: false, offlineFixture: true)
        connection.configureForOutboxTest(record, connected: true)
        let harness = ChatHarness(cache: disk, connection: connection)

        let convA = ConversationCache.id(server: record.address, profile: record.profileName, session: "session-a")
        let convB = ConversationCache.id(server: record.address, profile: record.profileName, session: "session-b")

        #expect(disk.save(
            CachedConversation(messages: [ChatMessage(isUser: true, text: "Cached in B")],
                               reading: nil, draft: nil, savedAt: Date()),
            id: convB,
            owner: owner
        ))

        harness.chat.switchForLayoutTest(to: "session-a", conversationID: convA)
        harness.messages = [ChatMessage(isUser: true, text: "Live in A")]

        harness.chat.switchForLayoutTest(to: "session-b", conversationID: convB)
        #expect(harness.chat.storedKey == "session-b")
        #expect(harness.chat.runtimeID == "session-b")
        #expect(harness.chat.shownID == convB)
        #expect(harness.messages.map(\.text) == ["Cached in B"])

        harness.chat.switchForLayoutTest(to: "session-a", conversationID: convA)
        #expect(harness.chat.storedKey == "session-a")
        #expect(harness.chat.runtimeID == "session-a")
        #expect(harness.chat.shownID == convA)
        #expect(harness.messages.map(\.text) == ["Live in A"])
    }

#if DEBUG
    @Test("UI harness activation requires an explicit -uiHarness YES launch argument, never UserDefaults")
    func uiHarnessRequiresExplicitLaunchArgument() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: "uiHarness")
        defer {
            if let previous { defaults.set(previous, forKey: "uiHarness") } else { defaults.removeObject(forKey: "uiHarness") }
        }
        defaults.set(true, forKey: "uiHarness")
        #expect(!isUIHarnessLaunch(["Hermes"]))
        #expect(!isUIHarnessLaunch(["Hermes", "-uiHarness"]))
        #expect(!isUIHarnessLaunch(["Hermes", "-uiHarness", "NO"]))
        #expect(isUIHarnessLaunch(["Hermes", "-uiHarness", "YES"]))
    }

    @Test("HarnessGateway admits valid keyboard prompt submissions and rejects malformed ones")
    func harnessGatewayPromptSubmitContract() async throws {
        let gateway = HarnessGateway()
        let accepted = try await gateway.call("prompt.submit", [
            "session_id": "keyboard",
            "text": "Synthetic prompt",
            "queued": true,
        ])
        #expect(accepted["status"] as? String == "streaming")

        await #expect(throws: Error.self) {
            _ = try await gateway.call("prompt.submit", [
                "session_id": "other",
                "text": "Synthetic prompt",
                "queued": true,
            ])
        }
        await #expect(throws: Error.self) {
            _ = try await gateway.call("prompt.submit", [
                "session_id": "keyboard",
                "text": "",
                "queued": true,
            ])
        }
        await #expect(throws: Error.self) {
            _ = try await gateway.call("prompt.submit", [
                "session_id": "keyboard",
                "text": "Synthetic prompt",
                "queued": false,
            ])
        }
    }

    @Test("HarnessModel isolates disposable caches and fences connection and attachment I/O")
    func harnessModelIsolatesCacheAndFencesTransport() async throws {
        let defaults = UserDefaults.standard
        let previousPage = defaults.object(forKey: "harnessPage")
        let previousScenario = defaults.object(forKey: "harnessScenario")
        let previousFetchResult = AttachmentImages.shared.fetchResult
        let previousFetchFile = AttachmentImages.shared.fetchFile
        defer {
            if let previousPage { defaults.set(previousPage, forKey: "harnessPage") } else { defaults.removeObject(forKey: "harnessPage") }
            if let previousScenario { defaults.set(previousScenario, forKey: "harnessScenario") } else { defaults.removeObject(forKey: "harnessScenario") }
            AttachmentImages.shared.fetchResult = previousFetchResult
            AttachmentImages.shared.fetchFile = previousFetchFile
        }

        defaults.set("conversation", forKey: "harnessPage")
        defaults.set("static", forKey: "harnessScenario")

        let first = HarnessModel()
        let second = HarnessModel()
        defer {
            try? FileManager.default.removeItem(at: first.chat.cache.directory)
            try? FileManager.default.removeItem(at: second.chat.cache.directory)
        }

        #expect(first.chat.cache.directory != second.chat.cache.directory)
        #expect(first.chat.cache.directory.lastPathComponent.hasPrefix("UITestTranscript-"))
        #expect(first.chat.cache.directory.lastPathComponent != "UITestTranscript-return-v2")

        let base = try #require(URL(string: "https://ui-fixture.invalid"))
        await #expect(throws: Error.self) {
            _ = try await first.connection.probe(base: base)
        }
        await #expect(throws: Error.self) {
            _ = try await first.connection.signedRequest(path: "api/status")
        }

        let defaultFetch = try #require(AttachmentImages.shared.fetchResult)
        let defaultOutcome = await defaultFetch(first.chat.attachmentScope, "/host/cache/wide.jpg")
        if case .unavailable = defaultOutcome {
            // Expected default fenced outcome.
        } else {
            Issue.record("Expected HarnessModel default attachment fetch to be .unavailable")
        }
    }

    @Test("HarnessModel streaming, reader, and images scenarios satisfy runtime streaming and scope contracts")
    func harnessModelStreamingAndImagesScenariosObeyRuntimeContracts() async throws {
        let defaults = UserDefaults.standard
        let previousPage = defaults.object(forKey: "harnessPage")
        let previousScenario = defaults.object(forKey: "harnessScenario")
        let previousFetchResult = AttachmentImages.shared.fetchResult
        let previousFetchFile = AttachmentImages.shared.fetchFile
        defer {
            if let previousPage { defaults.set(previousPage, forKey: "harnessPage") } else { defaults.removeObject(forKey: "harnessPage") }
            if let previousScenario { defaults.set(previousScenario, forKey: "harnessScenario") } else { defaults.removeObject(forKey: "harnessScenario") }
            AttachmentImages.shared.fetchResult = previousFetchResult
            AttachmentImages.shared.fetchFile = previousFetchFile
        }

        defaults.set("conversation", forKey: "harnessPage")
        defaults.set("streaming", forKey: "harnessScenario")

        let streamingModel = HarnessModel()
        defer { try? FileManager.default.removeItem(at: streamingModel.chat.cache.directory) }
        streamingModel.seedConversation("streaming")
        #expect(streamingModel.chat.isStreaming)
        #expect(streamingModel.chat.streamingMessageID != nil)

        let readerModel = HarnessModel()
        defer { try? FileManager.default.removeItem(at: readerModel.chat.cache.directory) }
        readerModel.seedConversation("reader")
        #expect(readerModel.chat.isStreaming)
        #expect(readerModel.chat.streamingMessageID != nil)

        let imagesModel = HarnessModel()
        defer { try? FileManager.default.removeItem(at: imagesModel.chat.cache.directory) }
        imagesModel.seedConversation("images")
        let scopedFetch = try #require(AttachmentImages.shared.fetchResult)
        let ownOutcome = await scopedFetch(imagesModel.chat.attachmentScope, "/host/cache/wide.jpg")
        #expect(ownOutcome.data?.isEmpty == false)

        let foreignScope = AttachmentScope(server: "https://foreign.invalid", profile: "other", session: "harness")
        let foreignOutcome = await scopedFetch(foreignScope, "/host/cache/wide.jpg")
        if case .unavailable = foreignOutcome {
            // Expected scope isolation.
        } else {
            Issue.record("Expected foreign attachment scope to return .unavailable")
        }
    }
#endif
}
