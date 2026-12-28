import XCTest
@testable import Hermes

/// Parity P8, level 0: read-only Devices, Browser and Messaging status.
@MainActor
final class DevicesBrowserMessagingParityTests: XCTestCase {

    // MARK: Fixtures

    final class ScriptedTransport: HostStatusTransport {
        struct Call: Equatable { let read: HostStatusRead; let profile: String }
        var calls: [Call] = []
        var rpcReplies: [HostStatusRead: Result<[String: Any], Error>] = [:]
        var httpReplies: [HostStatusRead: Result<(status: Int, body: Data), Error>] = [:]
        var held: Set<HostStatusRead> = []
        var gates: [HostStatusRead: CheckedContinuation<Void, Never>] = [:]

        func get(_ read: HostStatusRead, profile: String) async throws -> (status: Int, body: Data) {
            calls.append(Call(read: read, profile: profile))
            if held.contains(read) { await withCheckedContinuation { gates[read] = $0 } }
            guard let reply = httpReplies[read] else { throw URLError(.cannotConnectToHost) }
            return try reply.get()
        }

        func rpc(_ read: HostStatusRead, profile: String) async throws -> [String: Any] {
            calls.append(Call(read: read, profile: profile))
            if held.contains(read) { await withCheckedContinuation { gates[read] = $0 } }
            guard let reply = rpcReplies[read] else { throw HermesRPCError(code: -1, message: "closed") }
            return try reply.get()
        }

        func waitUntilHeld(_ read: HostStatusRead) async {
            for _ in 0..<1000 where gates[read] == nil { await Task.yield() }
        }

        func release(_ read: HostStatusRead) {
            held.remove(read)
            gates.removeValue(forKey: read)?.resume()
        }
    }

    private static let alpha = HostDeviceStatusModel.Scope(server: "5:alpha|3:zed|1:A", profile: "default", generation: UUID())

    private func json(_ text: String) -> Data { Data(text.utf8) }

    private func displayReply(profile: String = "default", supported: Bool = true, installed: Bool = true,
                              running: Bool = true, holder: String = "agent") -> [String: Any] {
        ["profile": profile, "supported": supported, "installed": installed, "running": running,
         "geometry": "1280x800", "missing": [], "profile_key": profile,
         "lease": ["holder": holder, "since": 1.0, "epoch": 3, "viewer_hash": "abc"]]
    }

    private func readyTransport() -> ScriptedTransport {
        let t = ScriptedTransport()
        t.rpcReplies[.displayStatus] = .success(displayReply())
        t.rpcReplies[.browserStatus] = .success(["connected": true, "url": "ws://127.0.0.1:9222/devtools/browser/x"])
        t.httpReplies[.computerUseStatus] = .success((200, json(#"{"platform":"darwin","platform_supported":true,"installed":true,"ready":true,"accessibility":true,"screen_recording":true}"#)))
        t.httpReplies[.messagingPlatforms] = .success((200, json(#"{"signature":"s","platforms":[{"id":"telegram","name":"Telegram","enabled":true,"configured":true,"state":"connected","env_vars":[{"key":"TELEGRAM_BOT_TOKEN","redacted_value":"12…ab","value":null}]}],"available":[]}"#)))
        t.httpReplies[.messagingRelay] = .success((200, json(#"{"managed_by":"connector","portal_url":"https://p","platforms":[{"platform":"discord","bot_url":"https://b","accounts":[{"platform_user_id":"u1"},{"platform_user_id":"u2"}]}]}"#)))
        return t
    }

    // MARK: No write calls are representable

    func testEveryRepresentableReadIsAStatusRead() {
        let allowedRPC: [String: [String: String]] = ["display.status": [:], "browser.manage": ["action": "status"]]
        let allowedPaths: Set<String> = ["api/messaging/platforms", "api/messaging/relay", "api/tools/computer-use/status"]
        let forbidden = ["start", "stop", "acquire", "release", "observe", "thumbnail", "install", "approve",
                         "revoke", "link", "grant", "credential", "pairing", "import", "upload", "test", "ws", "switch"]
        XCTAssertEqual(HostStatusRead.allCases.count, 5)
        for read in HostStatusRead.allCases {
            switch read.transport {
            case .rpc:
                let method = read.rpcMethod ?? ""
                XCTAssertNil(read.path)
                let pinned = allowedRPC[method]
                XCTAssertNotNil(pinned, "\(read)")
                let params = read.rpcParams(profile: "p")
                XCTAssertEqual(params["profile"] as? String, "p")
                for (key, value) in pinned ?? [:] {
                    XCTAssertEqual(params[key] as? String, value, "\(read) must pin \(key)")
                }
                XCTAssertEqual(Set(params.keys), Set(["profile"] + Array((pinned ?? [:]).keys)))
            case .httpGet:
                XCTAssertNil(read.rpcMethod)
                XCTAssertTrue(read.rpcParams(profile: "p").isEmpty)
                XCTAssertTrue(allowedPaths.contains(read.path ?? ""), "\(read)")
            }
            let name = (read.rpcMethod ?? "") + "/" + (read.path ?? "")
            let segments = name.lowercased().split(whereSeparator: { "./-_".contains($0) }).map(String.init)
            for word in forbidden {
                XCTAssertFalse(segments.contains(word), "\(read) names a mutating verb: \(word)")
            }
        }
    }

    func testLiveSourcesContainNoWriteCalls() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for file in ["Hermes/DeviceCapabilityStatus.swift", "Hermes/SettingsDevicesParity.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let code = source.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            // Positive control: the fence reads real code in the same quoting style.
            if file.hasSuffix("DeviceCapabilityStatus.swift") {
                XCTAssertTrue(code.contains("\"display.status\""))
                XCTAssertTrue(code.contains("\"action\": \"status\""))
            }
            for needle in ["method: \"", "\"POST\"", "\"PUT\"", "\"PATCH\"", "\"DELETE\"", "json:",
                           "\"display.start\"", "\"display.stop\"", "\"display.observe\"", "\"display.lease", "\"display.install",
                           "\"display.thumbnail\"", "\"connect\"", "\"disconnect\"", "api/pairing", "relay/", "/link",
                           "permissions/grant", "credentials", ".call("] {
                XCTAssertFalse(code.contains(needle), "\(file) contains \(needle)")
            }
        }
    }

    func testModelIssuesOnlyAllowlistedReadsOncePerRefresh() async {
        let t = readyTransport()
        let model = HostDeviceStatusModel(transport: t, scope: { Self.alpha })
        await model.refresh(Set(HostStatusRead.allCases))
        XCTAssertEqual(t.calls.map(\.read), HostStatusRead.allCases)
        XCTAssertTrue(t.calls.allSatisfy { $0.profile == "default" })
        XCTAssertFalse(model.loading)
        // Only the reads a page asks for are sent.
        t.calls = []
        await model.refresh([.browserStatus])
        XCTAssertEqual(t.calls.map(\.read), [.browserStatus])
    }

    func testOnlyProfileScopedRoutesCarryProfileQuery() {
        XCTAssertTrue(HostStatusRead.messagingPlatforms.sendsProfileQuery)
        XCTAssertTrue(HostStatusRead.computerUseStatus.sendsProfileQuery)
        // The relay route answers for the gateway's launch profile only.
        XCTAssertFalse(HostStatusRead.messagingRelay.sendsProfileQuery)
    }

    // MARK: Happy path and privacy of parsed values

    func testReadySnapshotKeepsOnlyStatusFields() async {
        let model = HostDeviceStatusModel(transport: readyTransport(), scope: { Self.alpha })
        await model.refresh(Set(HostStatusRead.allCases))
        let s = model.snapshot
        XCTAssertEqual(s.display, .ready(HostDisplayStatus(supported: true, installed: true, running: true, holder: .agent)))
        XCTAssertEqual(s.browser, .ready(HostBrowserStatus(connected: true)))
        XCTAssertEqual(s.computerUse, .ready(HostComputerUseStatus(platformSupported: true, installed: true, ready: true)))
        XCTAssertEqual(s.channels, .ready([HostMessagingChannel(id: "telegram", name: "Telegram", state: "connected")]))
        XCTAssertEqual(s.relay, .ready([HostRelayPlatform(platform: "discord", linkedAccounts: 2)]))
        // No browser address, credential preview or account identifier is retained.
        XCTAssertEqual(Mirror(reflecting: HostBrowserStatus(connected: true)).children.compactMap(\.label), ["connected"])
        XCTAssertEqual(Set(Mirror(reflecting: HostMessagingChannel(id: "a", name: "b", state: "c")).children.compactMap(\.label)),
                       ["id", "name", "state"])
        XCTAssertEqual(Set(Mirror(reflecting: HostRelayPlatform(platform: "a", linkedAccounts: 1)).children.compactMap(\.label)),
                       ["platform", "linkedAccounts"])
    }

    func testDisplayParsing() {
        XCTAssertEqual(HostStatusParser.display(displayReply(holder: "human"), profile: "default").value?.holder, .human)
        XCTAssertEqual(HostStatusParser.display(displayReply(holder: "robot"), profile: "default").value?.holder, .unknown)
        XCTAssertEqual(HostStatusParser.display(displayReply(running: false), profile: "default").value?.running, false)
        XCTAssertEqual(HostStatusParser.display(displayReply(installed: false), profile: "default").value?.installed, false)
        XCTAssertEqual(HostStatusParser.display(displayReply(supported: false), profile: "default"), .unsupported)
    }

    func testChannelsHideUnconfiguredRowsAndDeduplicate() {
        let data = json(#"{"platforms":[{"id":"slack","name":"Slack","enabled":false,"configured":false,"state":"disabled"},{"id":"telegram","name":"","enabled":true,"configured":false,"state":"not_configured"},{"id":"telegram","name":"Dup","enabled":true,"configured":true,"state":"connected"}]}"#)
        XCTAssertEqual(HostStatusParser.channels(data), .ready([HostMessagingChannel(id: "telegram", name: "telegram", state: "not_configured")]))
        XCTAssertEqual(HostStatusParser.channels(json(#"{"platforms":[]}"#)), .ready([]))
    }

    func testComputerUseStates() {
        XCTAssertEqual(HostStatusParser.computerUse(json(#"{"platform_supported":false,"installed":false}"#)), .unsupported)
        XCTAssertEqual(HostStatusParser.computerUse(json(#"{"platform_supported":true,"installed":false,"ready":null}"#)),
                       .ready(HostComputerUseStatus(platformSupported: true, installed: false, ready: nil)))
        XCTAssertEqual(HostStatusParser.computerUse(json(#"{"platform_supported":true,"installed":true,"ready":false}"#)).value?.ready, false)
    }

    func testChannelLabelsArePlainAndUnknownStatesStayUnknown() {
        XCTAssertEqual(HostStatusParser.channelLabel("connected"), "Connected")
        XCTAssertEqual(HostStatusParser.channelLabel("fatal"), "Error")
        XCTAssertEqual(HostStatusParser.channelLabel("gateway_stopped"), "Gateway stopped")
        XCTAssertEqual(HostStatusParser.channelLabel("something_new"), "Unknown")
    }

    // MARK: Malformed responses

    func testMalformedRepliesAreUnavailableNeverOff() {
        XCTAssertEqual(HostStatusParser.display([:], profile: "default"), .unavailable)
        XCTAssertEqual(HostStatusParser.display(["supported": true, "installed": true, "running": "yes", "lease": ["holder": "agent"]], profile: "default"), .unavailable)
        XCTAssertEqual(HostStatusParser.display(["supported": true, "installed": true, "running": true], profile: "default"), .unavailable)
        XCTAssertEqual(HostStatusParser.browser(["connected": "true"]), .unavailable)
        XCTAssertEqual(HostStatusParser.browser([:]), .unavailable)
        XCTAssertEqual(HostStatusParser.computerUse(json("not json")), .unavailable)
        XCTAssertEqual(HostStatusParser.computerUse(json(#"{"installed":true}"#)), .unavailable)
        XCTAssertEqual(HostStatusParser.channels(json(#"{"platforms":{}}"#)), .unavailable)
        XCTAssertEqual(HostStatusParser.channels(json(#"{"platforms":[{"id":"x","enabled":true}]}"#)), .unavailable)
        XCTAssertEqual(HostStatusParser.channels(json("[]")), .unavailable)
        XCTAssertEqual(HostStatusParser.relay(json(#"{"platforms":[{"platform":"discord"}]}"#)), .unavailable)
        XCTAssertEqual(HostStatusParser.relay(json(#"{"error":"x"}"#)), .unavailable)
    }

    // MARK: Unsupported versions and failures

    func testMissingRoutesAndMethodsAreUnsupported() async {
        let t = ScriptedTransport()
        t.rpcReplies[.displayStatus] = .failure(HermesRPCError(code: -32601, message: "unknown method: display.status"))
        t.rpcReplies[.browserStatus] = .failure(HermesRPCError(code: -32601, message: "unknown method"))
        t.httpReplies[.computerUseStatus] = .success((404, json(#"{"detail":"Not Found"}"#)))
        t.httpReplies[.messagingPlatforms] = .success((405, Data()))
        t.httpReplies[.messagingRelay] = .success((404, Data()))
        let model = HostDeviceStatusModel(transport: t, scope: { Self.alpha })
        await model.refresh(Set(HostStatusRead.allCases))
        XCTAssertEqual(model.snapshot.display, .unsupported)
        XCTAssertEqual(model.snapshot.browser, .unsupported)
        XCTAssertEqual(model.snapshot.computerUse, .unsupported)
        XCTAssertEqual(model.snapshot.channels, .unsupported)
        XCTAssertEqual(model.snapshot.relay, .unsupported)
    }

    func testRefusalsAndTransportErrorsAreUnavailable() async {
        let t = ScriptedTransport()
        t.rpcReplies[.displayStatus] = .failure(HermesRPCError(code: 5300, message: "boom"))
        t.rpcReplies[.browserStatus] = .failure(HermesRPCError(code: -2, message: "timeout"))
        t.httpReplies[.computerUseStatus] = .success((401, Data()))
        t.httpReplies[.messagingPlatforms] = .success((500, Data()))
        t.httpReplies[.messagingRelay] = .success((503, json(#"{"detail":{"code":"gateway_not_answering"}}"#)))
        let model = HostDeviceStatusModel(transport: t, scope: { Self.alpha })
        await model.refresh(Set(HostStatusRead.allCases))
        XCTAssertEqual(model.snapshot.display, .unavailable)
        XCTAssertEqual(model.snapshot.browser, .unavailable)
        XCTAssertEqual(model.snapshot.computerUse, .unavailable)
        XCTAssertEqual(model.snapshot.channels, .unavailable)
        XCTAssertEqual(model.snapshot.relay, .unavailable)
        // A network error (no reply scripted) is also unavailable.
        t.httpReplies[.messagingPlatforms] = nil
        await model.refresh([.messagingPlatforms])
        XCTAssertEqual(model.snapshot.channels, .unavailable)
    }

    // MARK: Scope fencing and stale replies

    func testReplyForAnotherProfileIsDropped() async {
        let t = readyTransport()
        t.rpcReplies[.displayStatus] = .success(displayReply(profile: "work"))
        let model = HostDeviceStatusModel(transport: t, scope: { Self.alpha })
        await model.refresh([.displayStatus])
        XCTAssertEqual(model.snapshot.display, .unavailable)
    }

    func testNoScopeMeansNoRequestsAndEmptySnapshot() async {
        let t = readyTransport()
        var scope: HostDeviceStatusModel.Scope? = Self.alpha
        let model = HostDeviceStatusModel(transport: t, scope: { scope })
        await model.refresh([.browserStatus])
        XCTAssertEqual(model.snapshot.browser.value?.connected, true)
        scope = nil
        t.calls = []
        await model.refresh(Set(HostStatusRead.allCases))
        XCTAssertTrue(t.calls.isEmpty)
        XCTAssertEqual(model.snapshot, HostDeviceStatusSnapshot())
    }

    func testScopeChangeClearsPreviousScopesValues() async {
        let t = readyTransport()
        var scope = Self.alpha
        let model = HostDeviceStatusModel(transport: t, scope: { scope })
        await model.refresh([.browserStatus, .displayStatus])
        XCTAssertNotNil(model.snapshot.display.value)
        scope = .init(server: Self.alpha.server, profile: "work", generation: Self.alpha.generation)
        t.rpcReplies[.displayStatus] = .success(displayReply(profile: "work", running: false))
        await model.refresh([.displayStatus])
        XCTAssertEqual(model.snapshot.browser, .unknown, "values from the old profile must not survive")
        XCTAssertEqual(model.snapshot.display.value?.running, false)
        XCTAssertEqual(t.calls.last, .init(read: .displayStatus, profile: "work"))
    }

    func testStaleReplyAfterSignInChangeIsDiscarded() async {
        let t = readyTransport()
        var scope = Self.alpha
        let model = HostDeviceStatusModel(transport: t, scope: { scope })
        t.held = [.displayStatus]
        let pending = Task { await model.refresh([.displayStatus, .browserStatus]) }
        await t.waitUntilHeld(.displayStatus)
        XCTAssertTrue(model.loading)
        scope = .init(server: Self.alpha.server, profile: "default", generation: UUID())
        t.release(.displayStatus)
        await pending.value
        XCTAssertEqual(model.snapshot.display, .unknown)
        XCTAssertEqual(model.snapshot.browser, .unknown, "the stale load must stop, not continue")
        XCTAssertEqual(t.calls.map(\.read), [.displayStatus])
    }

    func testOlderLoadCannotOverwriteNewerOne() async {
        let t = readyTransport()
        let model = HostDeviceStatusModel(transport: t, scope: { Self.alpha })
        t.held = [.browserStatus]
        let older = Task { await model.refresh([.browserStatus]) }
        await t.waitUntilHeld(.browserStatus)
        // A newer load answers "not connected" first.
        t.held = []
        let olderGate = t.gates.removeValue(forKey: .browserStatus)
        t.rpcReplies[.browserStatus] = .success(["connected": false])
        await model.refresh([.browserStatus])
        XCTAssertEqual(model.snapshot.browser.value?.connected, false)
        // The older reply now arrives and must be ignored.
        olderGate?.resume()
        await older.value
        XCTAssertEqual(model.snapshot.browser.value?.connected, false)
        XCTAssertFalse(model.loading)
    }

    func testCancelledLoadPublishesNothing() async {
        let t = readyTransport()
        let model = HostDeviceStatusModel(transport: t, scope: { Self.alpha })
        t.held = [.messagingPlatforms]
        let pending = Task { await model.refresh([.messagingPlatforms, .messagingRelay]) }
        await t.waitUntilHeld(.messagingPlatforms)
        pending.cancel()
        t.release(.messagingPlatforms)
        await pending.value
        XCTAssertEqual(model.snapshot.channels, .unknown)
        XCTAssertEqual(model.snapshot.relay, .unknown)
    }
}
