import Foundation
import Testing
@testable import Hermes

// Run only on a fresh isolated simulator: HermesConnection.save writes its Keychain.
@Suite("Switch socket fixture", .serialized, .enabled(if: ProcessInfo.processInfo.environment["HERMES_SOCKET_FIXTURE"] == "1"))
@MainActor
struct SwitchSocketFixtureTests {
    private let address = "http://127.0.0.1:43891"

    private func control(_ values: [String: Any]) async throws {
        var request = URLRequest(url: URL(string: address + "/fixture/control")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: values)
        let (_, response) = try await URLSession.shared.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
    }

    private func rows(_ path: String) async throws -> [[String: Any]] {
        let (data, _) = try await URLSession.shared.data(from: URL(string: address + path)!)
        return try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    }

    private func wait(attempts: Int = 160, _ condition: () async throws -> Bool) async throws {
        for _ in 0..<attempts {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Timed out waiting for fixture state")
        throw CancellationError()
    }

    private func reset(_ settings: [String: Any] = [:]) async throws {
        // A previous active-run test can leave its parked gateway alive.
        try await control(["disconnect": true])
        try await wait { try await rows("/fixture/subscriptions").isEmpty }
        var values = settings
        values["reset"] = true
        try await control(values)
    }

    private func makeChat(capture: (([ChatMessage]) -> Void)? = nil) async throws -> (HermesConnection, HermesChat) {
        Keychain.set("probe", forKey: "fixture-keychain-probe")
        try #require(Keychain.string(forKey: "fixture-keychain-probe") == "probe", "Fixture requires a working isolated simulator Keychain")
        Keychain.set(nil, forKey: "fixture-keychain-probe")
        let connection = HermesConnection(loadSavedServer: false)
        try connection.save(address: address, username: "", password: "")
        await connection.connect()
        try #require(connection.state == .connected)
        let chat = HermesChat()
        let presence = PresenceStore()
        var messages: [ChatMessage] = []
        chat.configure(connection: connection, presence: presence,
            append: { messages.append($0) },
            update: { id, change in if let i = messages.firstIndex(where: { $0.id == id }) { change(&messages[i]) } },
            replaceAll: { messages = $0; capture?(messages) },
            remove: { id in messages.removeAll { $0.id == id } },
            provide: { messages })
        return (connection, chat)
    }

    private func attach(_ chat: HermesChat, _ key: String, attempts: Int = 160) async throws {
        chat.switchSession(to: key)
        try await wait(attempts: attempts) { chat.attached && chat.currentKey == key }
    }

    @Test("A previously disconnected sidebar reloads after dashboard sign-in before a slow gateway resume")
    func sidebarLoadsIndependentlyOfGateway() async throws {
        try await reset(["session_rows": [["id": "fixture-b", "title": "Existing side chat", "message_count": 2]],
                         "resume_delay": 4])
        let (connection, chat) = try await makeChat()
        defer { chat.detach(); connection.removeServer() }
        connection.disconnect()
        chat.refreshSessions()
        #expect(chat.sessions.isEmpty)
        await connection.connect()
        try #require(connection.state == .connected)
        chat.switchSession(to: "fixture-a")
        try await wait(attempts: 60) { chat.sessions.contains { $0.id == "fixture-b" } }
        #expect(!chat.attached, "The REST directory must not wait for session.resume")
        try await wait { chat.attached && chat.currentKey == "fixture-a" }
    }

    @Test("A desktop prompt arrives while the phone remains attached; a delayed previous-chat page is discarded")
    func desktopTranscriptCatchup() async throws {
        let anchor: [String: Any] = ["role":"assistant", "content":"Fixture anchor", "row_id":101]
        let remote: [String: Any] = ["role":"user", "content":"Desktop-only prompt", "row_id":102]
        try await reset(["transcripts":["fixture-a":[anchor]]])
        var visible: [ChatMessage] = []
        let (connection, chat) = try await makeChat { visible = $0 }
        defer { chat.detach(); connection.removeServer() }
        try await attach(chat, "fixture-a")
        try await control(["transcripts":["fixture-a":[anchor, remote]],
                           "event":["type":"message.start","session_id":"fixture-a","payload":["turn_id":"desktop-turn"]]])
        try await wait { visible.contains { $0.text == "Desktop-only prompt" } }
        #expect(visible.filter { $0.text == "Desktop-only prompt" }.count == 1)
        #expect(visible.firstIndex { $0.text == "Desktop-only prompt" } == 1)
        let late: [String: Any] = ["role":"user", "content":"Do not cross sessions", "row_id":103]
        let earlierReads = try await rows("/fixture/events").filter { $0["event"] as? String == "transcript" && $0["session_id"] as? String == "fixture-a" }.count
        try await control(["transcript_delay":0.7, "transcripts":["fixture-a":[anchor, remote, late]],
                           "event":["type":"session.updated","session_id":"fixture-a","payload":[:]]])
        try await wait { try await rows("/fixture/events").filter { $0["event"] as? String == "transcript" && $0["session_id"] as? String == "fixture-a" }.count > earlierReads }
        try await attach(chat, "fixture-b")
        try await Task.sleep(for: .seconds(1))
        #expect(!visible.contains { $0.text == "Do not cross sessions" })
        #expect(chat.currentKey == "fixture-b")
    }

    @Test("Cancelling a slow catalog abandons the request and a retry is scoped and cached")
    func cancelledModelCatalog() async throws {
        try await reset(["model_delay":12])
        let (connection, chat) = try await makeChat()
        defer { chat.detach(); connection.removeServer() }
        try await attach(chat, "fixture-a")
        let target = try #require(chat.controlTarget)
        let pending = Task { try await chat.modelOptions(for: target) }
        try await wait { try await rows("/fixture/events").contains { $0["method"] as? String == "model.options" } }
        let start = ContinuousClock.now
        pending.cancel()
        do { _ = try await pending.value; Issue.record("Cancelled model catalog returned success") }
        catch { #expect(error is CancellationError) }
        #expect(start.duration(to: .now) < .seconds(2), "Cancelled read waited for its network timeout")
        try await control(["model_delay":0])
        let options = try await chat.modelOptions(for: target)
        #expect(options.providers.first?.models == ["fixture-model", "fixture-other"])
        _ = try await chat.modelOptions(for: target)
        let calls = try await rows("/fixture/events").filter { $0["method"] as? String == "model.options" }
        #expect(calls.count == 2, "Same-scope reopen missed its short-lived catalog cache")
    }

    @Test("Idle A to B to A reuses the socket with exact detach tokens")
    func idleReuse() async throws {
        try await reset()
        let (connection, chat) = try await makeChat()
        defer { chat.detach(); connection.removeServer() }
        for key in ["fixture-a", "fixture-b", "fixture-a"] { try await attach(chat, key) }
        let events = try await rows("/fixture/events")
        let resumes = events.filter { $0["event"] as? String == "subscribed" }
        let detaches = events.filter { $0["event"] as? String == "detached" }
        #expect(resumes.count == 3)
        #expect(Set(resumes.compactMap { $0["socket"] as? Int }).count == 1)
        #expect(detaches.count == 2)
        for (resume, detach) in zip(resumes, detaches) {
            #expect(resume["socket"] as? Int == detach["socket"] as? Int)
            #expect(resume["session_id"] as? String == detach["session_id"] as? String)
            #expect(resume["subscription_id"] as? String == detach["subscription_id"] as? String)
            #expect(detach["detached"] as? Bool == true)
        }
        let live = try await rows("/fixture/subscriptions")
        #expect(live.count == 1)
        #expect(live.first?["session_id"] as? String == "fixture-a")
    }

    @Test("Healthy socket remains connected while a conversation hydrates")
    func presenceDuringSwitch() async throws {
        try await reset()
        let connection = HermesConnection(loadSavedServer: false)
        try connection.save(address: address, username: "", password: "")
        await connection.connect()
        try #require(connection.state == .connected)
        let presence = PresenceStore()
        presence.applyServer(configured: true, state: .connected)
        let chat = HermesChat()
        var messages: [ChatMessage] = []
        chat.configure(connection: connection, presence: presence,
                       append: { messages.append($0) },
                       update: { id, change in if let i = messages.firstIndex(where: { $0.id == id }) { change(&messages[i]) } },
                       replaceAll: { messages = $0 },
                       remove: { id in messages.removeAll { $0.id == id } },
                       provide: { messages })
        defer { chat.detach(); connection.removeServer() }
        try await attach(chat, "fixture-a")
        #expect(presence.chatAttached)
        try await control(["resume_delay": 0.6])
        chat.switchSession(to: "fixture-b")
        #expect(presence.chatAttached)
        try await wait { try await rows("/fixture/events").contains { $0["method"] as? String == "session.resume" && ($0["params"] as? [String: Any])?["session_id"] as? String == "fixture-b" } }
        #expect(presence.chatAttached)
        try await wait { chat.attached && chat.currentKey == "fixture-b" }
        #expect(presence.chatAttached)
    }

    @Test("Rapid A to B to A keeps the latest attachment")
    func rapidSwitch() async throws {
        try await reset()
        let (connection, chat) = try await makeChat()
        defer { chat.detach(); connection.removeServer() }
        try await attach(chat, "fixture-a")
        try await control(["resume_delay": 0.6])
        chat.switchSession(to: "fixture-b")
        try await wait { try await rows("/fixture/events").contains { $0["method"] as? String == "session.resume" && ($0["params"] as? [String: Any])?["session_id"] as? String == "fixture-b" } }
        chat.switchSession(to: "fixture-a")
        try await wait { chat.attached && chat.currentKey == "fixture-a" }
        try await Task.sleep(for: .seconds(1))
        #expect(chat.attached && chat.currentKey == "fixture-a")
        let live = try await rows("/fixture/subscriptions")
        #expect(live.count == 1)
        #expect(live.first?["session_id"] as? String == "fixture-a")
    }

    @Test("Switch during delayed detach cannot reclaim the new socket")
    func switchDuringDetach() async throws {
        try await reset()
        let (connection, chat) = try await makeChat()
        defer { chat.detach(); connection.removeServer() }
        try await attach(chat, "fixture-a")
        try await control(["detach_delay": 0.6])
        chat.switchSession(to: "fixture-b")
        try await wait { try await rows("/fixture/events").contains { $0["method"] as? String == "session.detach" } }
        chat.switchSession(to: "fixture-a")
        try await wait { chat.attached && chat.currentKey == "fixture-a" }
        try await Task.sleep(for: .seconds(1))
        #expect(chat.attached && chat.currentKey == "fixture-a")
        let live = try await rows("/fixture/subscriptions")
        #expect(live.count == 1)
        #expect(live.first?["session_id"] as? String == "fixture-a")
    }

    @Test("Lost detach reply closes the ambiguous socket before switching")
    func ambiguousDetach() async throws {
        try await reset()
        let (connection, chat) = try await makeChat()
        defer { chat.detach(); connection.removeServer() }
        try await attach(chat, "fixture-a")
        try await control(["drop_detach_reply": true])
        // The gateway's default RPC timeout is 30 seconds.
        try await attach(chat, "fixture-b", attempts: 800)
        let events = try await rows("/fixture/events")
        #expect(events.contains { $0["event"] as? String == "reply_dropped" && $0["method"] as? String == "session.detach" })
        let resumed = events.filter { $0["event"] as? String == "subscribed" }
        try #require(resumed.count >= 2)
        #expect(resumed[0]["socket"] as? Int != resumed.last?["socket"] as? Int)
        let live = try await rows("/fixture/subscriptions")
        #expect(live.count == 1)
        #expect(live.first?["session_id"] as? String == "fixture-b")
    }

    @Test("Active run remains subscribed on its own socket")
    func activeRun() async throws {
        try await reset(["running_sessions": ["fixture-a"]])
        let (connection, chat) = try await makeChat()
        defer { chat.detach(); connection.removeServer() }
        try await attach(chat, "fixture-a")
        try await attach(chat, "fixture-b")
        let live = try await rows("/fixture/subscriptions")
        #expect(Set(live.compactMap { $0["session_id"] as? String }) == Set(["fixture-a", "fixture-b"]))
        #expect(Set(live.compactMap { $0["socket"] as? Int }).count == 2)
        #expect(chat.backgroundRuns.values.contains { $0.storedKey == "fixture-a" })
    }

    @Test("A genuine disconnect establishes a new subscription")
    func genuineDisconnect() async throws {
        try await reset()
        let (connection, chat) = try await makeChat()
        defer { chat.detach(); connection.removeServer() }
        try await attach(chat, "fixture-a")
        let before = try #require(try await rows("/fixture/subscriptions").first)
        try await control(["disconnect": true])
        try await wait {
            let live = try await rows("/fixture/subscriptions")
            return live.contains { ($0["session_id"] as? String) == "fixture-a" && ($0["socket"] as? Int) != (before["socket"] as? Int) }
        }
        #expect(chat.attached && chat.currentKey == "fixture-a")
    }
}
