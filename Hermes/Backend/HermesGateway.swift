import Foundation

/// An RPC failure from the gateway: the host's own error
/// object, kept whole — callers decide what a code means.
struct HermesRPCError: Error {
    var code: Int
    var message: String
    var data: [String: Any]?
}

/// The gateway socket: one WebSocket to the dashboard
/// carrying JSON-RPC 2.0, following Hermex's framing
/// (MIT, adapted). Requests take numeric ids from a
/// per-socket counter; `event` frames are notifications;
/// a string id with a method is a request FROM the host
/// (an approval, a question, a credential prompt); replies
/// to those are bare response frames with the same id.
///
/// The socket is a dumb pipe on purpose: handshake,
/// keepalive and silence detection live here, while the
/// conversation policy (attach, replay, recovery) lives
/// in HermesChat.
@MainActor
open class HermesGateway {
    var onEvent: (([String: Any]) -> Void)?
    var onServerRequest: (([String: Any]) -> Void)?
    var onClose: ((String) -> Void)?

    private(set) var isOpen = false
    var canonical = false
    private(set) var replayEpoch: String?

    private var task: URLSessionWebSocketTask?
    private var socketGeneration = 0
    private var receiveLoop: Task<Void, Never>?
    private var keepaliveLoop: Task<Void, Never>?
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    static let maximumPendingCalls = 128

    private func takePending(_ id: Int) -> CheckedContinuation<[String: Any], Error>? {
        deadlines.removeValue(forKey: id)?.cancel()
        return pending.removeValue(forKey: id)
    }
    private var lastFrameAt = Date()
    private var lastPingAt = Date()
    private var pingCount = 0

    /// Opens the socket and runs the handshake: the first
    /// frame must be `gateway.ready`, then the client
    /// declares it can take server requests — required
    /// since hermes-agent 0.21.4, or the host refuses every
    /// approval and question it would send.
    func connect(connection: HermesConnection, base: URL) async throws {
        close(notify: false)
        let generation = socketGeneration
        let authGeneration = connection.authenticationGeneration
        let httpSession = connection.webSocketSession
        guard connection.server?.baseURL == base, HermesAddress.isAllowedTransport(base) else {
            throw HermesRPCError(code: -1, message: "The server connection changed.")
        }

        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let basePath = components?.path ?? ""
        components?.path = basePath + (basePath.hasSuffix("/") ? "" : "/") + "api/ws"
        components?.scheme = base.scheme == "https" ? "wss" : "ws"
        var url = components?.url ?? base

        var request = URLRequest(url: url)
        if let token = connection.openToken {
            // Open mode: the page token rides as a query item,
            // with no subprotocol.
            var query = URLComponents(url: url, resolvingAgainstBaseURL: false)
            query?.queryItems = [URLQueryItem(name: "token", value: token)]
            url = query?.url ?? url
            request = URLRequest(url: url)
        } else {
            let ticket = try await connection.wsTicket()
            request.setValue("hermes-gateway-v1, hermes-gateway-ticket.\(ticket)",
                             forHTTPHeaderField: "Sec-WebSocket-Protocol")
        }

        guard generation == socketGeneration, authGeneration == connection.authenticationGeneration,
              !Task.isCancelled else { throw CancellationError() }
        let socket = Self.makeSocket(request: request, session: httpSession)
        task = socket
        socket.resume()
        lastFrameAt = Date()
        startReceiveLoop()
        startKeepalive()

        // The handshake completes inside the receive loop:
        // it resumes this continuation on gateway.ready, or
        // fails it on anything else. A greeting that beat
        // the continuation here is stashed and applied.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if readyStash != nil {
                readyStash = nil
                continuation.resume()
            } else {
                readyContinuation = continuation
            }
        }
        guard generation == socketGeneration, authGeneration == connection.authenticationGeneration,
              !Task.isCancelled else { throw CancellationError() }
        do {
            _ = try await call("client.capabilities", ["server_requests": true])
        } catch let error as HermesRPCError where error.code == -32601 {
            // An older host without the method: fine.
        }
        guard generation == socketGeneration, authGeneration == connection.authenticationGeneration,
              !Task.isCancelled else { throw CancellationError() }
        if canonical {
            // Attribution only: announce a mobile client, never a desktop
            // device or a grant. Older hosts may not understand this field.
            // Keep the capability declaration above independent.
            _ = try? await call("client.capabilities", ["client": ["name": "coco", "kind": "mobile"]])
        }
        guard generation == socketGeneration, authGeneration == connection.authenticationGeneration,
              !Task.isCancelled else { throw CancellationError() }
        isOpen = true
    }

    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var readyStash: Bool?
    private var greeted = false

    func close(notify: Bool = true) {
        socketGeneration += 1
        readyStash = nil
        greeted = false
        receiveLoop?.cancel()
        keepaliveLoop?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isOpen = false
        let stranded = pending
        pending.removeAll()
        deadlines.values.forEach { $0.cancel() }
        deadlines.removeAll()
        stranded.values.forEach { $0.resume(throwing: HermesRPCError(code: -1, message: "The connection closed.")) }
        if let readyContinuation {
            self.readyContinuation = nil
            readyContinuation.resume(throwing: HermesRPCError(code: -1, message: "The connection closed."))
        }
        if notify { onClose?("closed") }
    }

    // MARK: - Calls

    /// One request, answered by its numeric id. The default
    /// deadline is the host's own: 30 seconds.
    /// The largest frame the socket accepts. URLSession's default is 1 MiB
    /// and closes the connection (code 1009) on anything bigger; the host
    /// sends a whole transcript in one `session.resume` reply, so a long
    /// chat was refused and never loaded. Hermex allows 16 MiB.
    static let maximumFrameBytes = 16 * 1024 * 1024

    static func makeSocket(request: URLRequest, session: URLSession = .shared) -> URLSessionWebSocketTask {
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = maximumFrameBytes
        return socket
    }

    open func call(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 30) async throws -> [String: Any] {
        #if DEBUG
        do {
            let result = try await callTraced(method, params, timeout: timeout)
            DebugConnectionTrace.rpc(method: method, result: result, error: nil)
            return result
        } catch {
            DebugConnectionTrace.rpc(method: method, result: nil, error: error)
            throw error
        }
        #else
        return try await callTraced(method, params, timeout: timeout)
        #endif
    }

    private func callTraced(_ method: String, _ params: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard let task else { throw HermesRPCError(code: -1, message: "The gateway is not open.") }
        guard pending.count < Self.maximumPendingCalls else {
            throw HermesRPCError(code: -1, message: "Too many outstanding gateway requests.")
        }
        let id = nextID
        nextID += 1
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: frame)
        guard data.count <= Self.maximumFrameBytes else {
            throw HermesRPCError(code: -1, message: "The request exceeds the gateway's frame limit.")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw HermesRPCError(code: -1, message: "Could not encode the request.")
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String: Any], Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError()); return
                }
                guard pending.count < Self.maximumPendingCalls, self.task === task else {
                    continuation.resume(throwing: HermesRPCError(code: -1, message: "Gateway changed or request capacity reached."))
                    return
                }
                pending[id] = continuation
                deadlines[id] = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    if let stranded = self?.takePending(id) {
                        stranded.resume(throwing: HermesRPCError(code: -2, message: "The dashboard took too long to answer."))
                    }
                }
                task.send(.string(text)) { error in
                    if error != nil {
                        Task { @MainActor [self] in
                            if let stranded = self.takePending(id) {
                                stranded.resume(throwing: HermesRPCError(code: -1, message: "The request could not be sent."))
                            }
                        }
                    }
                }
            }
        } onCancel: {
            guard method == "model.options" else { return }
            Task { @MainActor [weak self] in
                self?.takePending(id)?.resume(throwing: CancellationError())
            }
        }
    }

    /// A bare response frame — how canonical hosts take
    /// credential answers and legacy hosts take clarify
    /// answers: the request's own string id, a result, no
    /// method.
    func respond(id: String, result: [String: Any]) {
        send(frame: ["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func send(frame: [String: Any]) {
        guard let task, let data = try? JSONSerialization.data(withJSONObject: frame),
              data.count <= Self.maximumFrameBytes,
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { _ in }
    }

    // MARK: - Receiving

    private func startReceiveLoop() {
        receiveLoop = Task { @MainActor [weak self] in
            guard let self, let task = self.task else { return }
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard !Task.isCancelled, self.task === task else { return }
                    self.lastFrameAt = Date()
                    switch message {
                    case .string(let text): self.handle(text)
                    case .data(let data): if let text = String(data: data, encoding: .utf8) { self.handle(text) }
                    @unknown default: break
                    }
                } catch {
                    if !Task.isCancelled, self.task === task { self.close(notify: true) }
                    return
                }
            }
        }
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if frame["method"] as? String == "event" {
            let event = frame["params"] as? [String: Any] ?? [:]
            #if DEBUG
            if CompactionTrace.shouldRecord(event) {
                CompactionTrace.record("wire", event, context: "socket=\(socketGeneration) greeted=\(greeted) canonical=\(canonical)")
            }
            #endif
            // Only the greeting phase intercepts events. Once
            // greeted, events flow even before `isOpen` (the
            // capabilities call), instead of being dropped.
            if !greeted {
                if event["type"] as? String == "gateway.ready" {
                    let payload = event["payload"] as? [String: Any] ?? [:]
                    replayEpoch = payload["replay_epoch"] as? String
                    canonical = payload["session_authority"] as? Bool == true
                    readyStash = true
                    greeted = true
                    if let continuation = readyContinuation {
                        readyContinuation = nil
                        readyStash = nil
                        continuation.resume()
                    }
                } else if let continuation = readyContinuation {
                    readyContinuation = nil
                    continuation.resume(throwing: HermesRPCError(code: -1, message: "The gateway did not greet as expected."))
                }
                return
            }
            onEvent?(event)
            return
        }
        // A string id with a method: a request from the host.
        if frame["id"] is String, frame["method"] is String {
            onServerRequest?(frame)
            return
        }
        // A numeric id: a reply to one of our calls.
        if let id = frame["id"] as? Int, let continuation = takePending(id) {
            if let error = frame["error"] as? [String: Any] {
                continuation.resume(throwing: HermesRPCError(
                    code: error["code"] as? Int ?? -1,
                    message: error["message"] as? String ?? "The dashboard refused.",
                    data: error["data"] as? [String: Any]))
            } else if let result = frame["result"] as? [String: Any] {
                continuation.resume(returning: result)
            } else {
                // A bare `true`, `null` or string result is still
                // a success: the host accepted the call. Treating
                // it as a failure made answered approvals show
                // "Couldn't send" while the host had acted on them.
                continuation.resume(returning: ["value": frame["result"] ?? NSNull()])
            }
        }
    }

    /// gateway.ping every 15 s with a string id (its replies
    /// are never matched), and a 45 s silence deadline: any
    /// frame at all resets it; expiry drops the socket.
    private func startKeepalive() {
        keepaliveLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, self.task != nil else { return }
                if Date().timeIntervalSince(self.lastFrameAt) > 45 {
                    self.close(notify: true)
                    return
                }
                if Date().timeIntervalSince(self.lastPingAt) >= 15 {
                    self.lastPingAt = Date()
                    self.pingCount += 1
                    self.send(frame: ["jsonrpc": "2.0", "id": "heartbeat-\(self.pingCount)", "method": "gateway.ping"])
                }
            }
        }
    }
}

#if DEBUG
/// Temporary metadata-only diagnostic. No messages, reasoning, paths, raw
/// identifiers, URLs, credentials or arbitrary payload text are recorded.
@MainActor
enum CompactionTrace {
    static func shouldRecord(_ event: [String: Any]) -> Bool {
        guard let type = event["type"] as? String else { return false }
        return !["message.delta", "reasoning.delta", "tool.progress", "tool.generating", "subagent.progress"].contains(type)
    }

    private static func token(_ value: Any?) -> String {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= 64,
              value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                  || (48...57).contains($0) || [45, 46, 95].contains($0) }) else { return "-" }
        return value
    }

    private static func number(_ value: Any?) -> String {
        (value as? Int).map(String.init) ?? "-"
    }

    private static func boolean(_ value: Any?) -> String {
        (value as? Bool).map { $0 ? "true" : "false" } ?? "-"
    }

    static func record(_ stage: String, _ event: [String: Any], context: String) {
        let payload = event["payload"] as? [String: Any] ?? [:]
        let info = payload["info"] as? [String: Any] ?? [:]
        let fields = [
            "type=\(token(event["type"]))", "kind=\(token(payload["kind"]))",
            "status=\(token(payload["status"]))", "ready=\((payload["text"] as? String) == "ready")",
            "seq=\(number(event["seq"]))", "running=\(boolean(payload["running"]))",
            "infoRunning=\(boolean(info["running"]))",
            "gen=\(number(payload["execution_generation"] ?? event["execution_generation"]))",
            "authority=\(number(payload["authority_epoch"] ?? event["authority_epoch"]))",
            "lastSeq=\(number(payload["last_sequence"]))",
            "sessionPresent=\(event["session_id"] is String)",
            "payloadSessionPresent=\(payload["session_id"] is String)",
            "payloadStoredPresent=\(payload["stored_session_id"] is String)"
        ].joined(separator: " ")
        print("[CompactionTrace] \(Date().timeIntervalSince1970) \(stage) \(fields) \(context)")
    }
}
#endif
